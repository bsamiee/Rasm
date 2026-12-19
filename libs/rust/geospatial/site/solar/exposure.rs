use core::borrow::Borrow;
use core::hash::BuildHasher;
use core::num::NonZero;
use core::ops::{Bound, ControlFlow};
use std::collections::HashMap;
use std::hash::RandomState;

use itertools::Itertools as _;
use nalgebra::{Point3, UnitQuaternion, UnitVector3};
use ndarray::{Array1, Array2, Axis, ShapeBuilder as _};
use nonempty_collections::nev;
use rasm_proximity::rays::{Hit, map_batch};
use rasm_proximity::{Assembly, ProximityError};
use rayon::iter::{IndexedParallelIterator, IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use strict_num::NormalizedF64;
use typed_floats::tf64::PositiveFinite;
use uom::si::f64::{Ratio, Time};
use uom::si::ratio::ratio;
use uom::si::solid_angle::steradian;
use uom::si::time::second;

use super::dome::patches;
use super::{Input, finite, refused};
use crate::SiteError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SkyMeasure {
    ViewFactor,
    Exposure,
    VerticalComponent,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Sensor {
    pub point: Point3<f64>,
    pub normal: UnitVector3<f64>,
}

#[derive(Debug, Clone)]
pub struct Occlusion<'scene, S = RandomState> {
    pub assembly: &'scene Assembly,
    pub translucent: &'scene HashMap<usize, NormalizedF64, S>,
    pub offset: PositiveFinite,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<S> Occlusion<'_, S>
where S: BuildHasher + Sync
{
    pub fn incidence(&self, sensors: &[Sensor], directions: &[UnitVector3<f64>]) -> Result<Array2<f64>, SiteError> {
        refused(directions.iter().positions(|direction| !finite(direction.as_slice())).map(Input::Direction))?;
        let sensors = self.offset_sensors(sensors);
        let mut matrix = Array2::zeros((sensors.len(), directions.len()).f());
        matrix
            .axis_iter_mut(Axis(1))
            .into_par_iter()
            .zip(directions)
            .try_for_each(|(mut column, &direction)| self.expose(&sensors, direction, column.axis_iter_mut(Axis(0)).into_par_iter(), |cell, share, cosine| *cell.into_scalar() = share * cosine))?;
        Ok(matrix)
    }

    pub fn sun_hours<I>(&self, sensors: &[Sensor], suns: I) -> Result<Array1<Time>, SiteError>
    where I: IntoIterator<Item: Borrow<(UnitVector3<f64>, Time)>> {
        let checked = suns.into_iter().enumerate().map(|(index, sun)| match *sun.borrow() {
            (direction, _) if !finite(direction.as_slice()) => Err(SiteError::from(nev![Input::Direction(index)])),
            (_, duration) if !(duration.is_finite() && duration.get::<second>() >= 0.0) => Err(SiteError::from(nev![Input::Duration(index)])),
            (direction, duration) => Ok((direction, duration.get::<second>())),
        });
        let (received, _) = self.accumulated(sensors, checked, |cosine| f64::from(cosine > 0.0))?;
        Ok(received.mapv(Time::new::<second>))
    }

    pub fn sky_view(&self, sensors: &[Sensor], subdivision: NonZero<u8>, measure: SkyMeasure) -> Result<Array1<Ratio>, SiteError> {
        let luminance: fn(f64) -> f64 = match measure {
            SkyMeasure::ViewFactor | SkyMeasure::Exposure => |_| 1.0,
            SkyMeasure::VerticalComponent => |height| 2.0_f64.mul_add(height, 1.0) / 3.0,
        };
        let response: fn(f64) -> f64 = match measure {
            SkyMeasure::ViewFactor | SkyMeasure::VerticalComponent => |cosine| cosine,
            SkyMeasure::Exposure => |cosine| f64::from(cosine > 0.0),
        };
        let sky = patches(subdivision, UnitQuaternion::identity()).map(|patch| Ok((patch.direction, luminance(patch.direction.z) * patch.solid_angle.get::<steradian>())));
        let (received, horizontal) = self.accumulated(sensors, sky, response)?;
        Ok(received.mapv(|received| Ratio::new::<ratio>(received / horizontal)))
    }

    fn accumulated(
        &self,
        sensors: &[Sensor],
        weights: impl IntoIterator<Item = Result<(UnitVector3<f64>, f64), SiteError>>,
        response: impl Fn(f64) -> f64 + Sync,
    ) -> Result<(Array1<f64>, f64), SiteError> {
        let sensors = self.offset_sensors(sensors);
        let mut total = Array1::zeros(sensors.len());
        let horizontal = weights.into_iter().filter_ok(|(direction, _)| direction.z > 0.0).try_fold(0.0, |horizontal, weighted| {
            let (direction, weight) = weighted?;
            self.expose(&sensors, direction, total.axis_iter_mut(Axis(0)).into_par_iter(), |cell, share, cosine| {
                let sum = cell.into_scalar();
                *sum = (response(cosine) * share).mul_add(weight, *sum);
            })?;
            Ok::<_, SiteError>(response(direction.z).mul_add(weight, horizontal))
        })?;
        Ok((total, horizontal))
    }

    fn offset_sensors(&self, sensors: &[Sensor]) -> Vec<Sensor> { sensors.iter().map(|&sensor| Sensor { point: sensor.point + sensor.normal.into_inner() * self.offset.get(), ..sensor }).collect() }

    fn expose<T>(&self, sensors: &[Sensor], direction: UnitVector3<f64>, output: impl IndexedParallelIterator<Item = T>, write: impl Fn(T, f64, f64) + Sync) -> Result<(), ProximityError>
    where T: Send {
        let Self { assembly, translucent, offset } = *self;
        let rays = sensors.par_iter().zip(output).map(move |(&Sensor { point, normal }, cell)| {
            let cosine = normal.dot(&direction);
            let reach = match cosine {
                cosine if cosine > 0.0 => (Bound::Unbounded, Bound::Unbounded),
                _ => (Bound::Included(offset), Bound::Excluded(offset)),
            };
            ((cell, cosine.max(0.0)), (point, direction, reach))
        });
        let transmit = |share, hit: Hit| match share * translucent.get(&hit.element).copied().map_or_default(NormalizedF64::get) {
            0.0 => ControlFlow::Break(0.0),
            passed => ControlFlow::Continue(passed),
        };
        let shares = match translucent.len() {
            0 => map_batch(assembly, rays, |(cell, cosine), ray| write(cell, f64::from(!ray.occluded()), cosine)),
            _ => map_batch(assembly, rays, |(cell, cosine), ray| match ray.crossings().try_fold(1.0, transmit) {
                ControlFlow::Break(share) | ControlFlow::Continue(share) => write(cell, share, cosine),
            }),
        };
        shares.map(|_| ())
    }
}
