use core::borrow::Borrow;
use core::hash::BuildHasher;
use core::iter;
use core::num::NonZero;
use core::ops::Bound;
use std::collections::HashMap;
use std::hash::RandomState;

use itertools::{Either, Itertools as _};
use nalgebra::{Point3, UnitQuaternion, UnitVector3};
use ndarray::{Array1, Array2, Axis, ShapeBuilder as _};
use nonempty_collections::nev;
use rasm_proximity::rays::{crossings, occluded};
use rasm_proximity::{Assembly, ProximityError};
use rayon::iter::{IndexedParallelIterator as _, IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use strict_num::NormalizedF64;
use typed_floats::tf64::PositiveFinite;
use uom::si::f64::{Ratio, Time};
use uom::si::ratio::ratio;
use uom::si::solid_angle::steradian;
use uom::si::time::second;

use crate::dome::patches;
use crate::{Input, SolarError, finite, refused};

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
    pub fn incidence(&self, sensors: &[Sensor], directions: &[UnitVector3<f64>]) -> Result<Array2<f64>, SolarError> {
        refused(directions.iter().positions(|direction| !finite(direction.as_slice())).map(Input::Direction))?;
        let mut matrix = Array2::zeros((sensors.len(), directions.len()).f());
        matrix
            .axis_iter_mut(Axis(1))
            .into_par_iter()
            .zip(directions)
            .try_for_each(|(mut column, &direction)| self.exposed(sensors, direction).map(|values| iter::zip(&mut column, values).for_each(|(cell, (share, cosine))| *cell = share * cosine)))?;
        Ok(matrix)
    }

    pub fn sun_hours<I>(&self, sensors: &[Sensor], suns: I) -> Result<Array1<Time>, SolarError>
    where I: IntoIterator<Item: Borrow<(UnitVector3<f64>, Time)>> {
        let checked = suns.into_iter().enumerate().map(|(index, sun)| match *sun.borrow() {
            (direction, _) if !finite(direction.as_slice()) => Err(SolarError::from(nev![Input::Direction(index)])),
            (_, duration) if !(duration.is_finite() && duration.get::<second>() >= 0.0) => Err(SolarError::from(nev![Input::Duration(index)])),
            (direction, duration) => Ok((direction, duration.get::<second>())),
        });
        Ok(self.accumulated(sensors, checked, |cosine| f64::from(cosine > 0.0))?.mapv(Time::new::<second>))
    }

    pub fn sky_view(&self, sensors: &[Sensor], subdivision: NonZero<u8>, measure: SkyMeasure) -> Result<Array1<Ratio>, SolarError> {
        let luminance: fn(f64) -> f64 = match measure {
            SkyMeasure::ViewFactor | SkyMeasure::Exposure => |_| 1.0,
            SkyMeasure::VerticalComponent => |height| 2.0_f64.mul_add(height, 1.0) / 3.0,
        };
        let response: fn(f64) -> f64 = match measure {
            SkyMeasure::ViewFactor | SkyMeasure::VerticalComponent => |cosine| cosine,
            SkyMeasure::Exposure => |cosine| f64::from(cosine > 0.0),
        };
        let sky = patches(subdivision, UnitQuaternion::identity())
            .filter(|patch| patch.direction.z > 0.0)
            .map(|patch| (patch.direction, luminance(patch.direction.z) * patch.solid_angle.get::<steradian>()))
            .collect_vec();
        let horizontal = sky.iter().map(|&(direction, weight)| response(direction.z) * weight).sum::<f64>();
        let received = self.accumulated(sensors, sky.into_iter().map(Ok), response)?;
        Ok(received.mapv(|received| Ratio::new::<ratio>(received / horizontal)))
    }

    fn accumulated(&self, sensors: &[Sensor], weights: impl IntoIterator<Item = Result<(UnitVector3<f64>, f64), SolarError>>, response: impl Fn(f64) -> f64) -> Result<Array1<f64>, SolarError> {
        weights.into_iter().filter_ok(|(direction, _)| direction.z > 0.0).try_fold(Array1::zeros(sensors.len()), |mut total, weighted| {
            let (direction, weight) = weighted?;
            iter::zip(&mut total, self.exposed(sensors, direction)?).for_each(|(sum, (share, cosine))| *sum = (response(cosine) * share).mul_add(weight, *sum));
            Ok(total)
        })
    }

    fn exposed(&self, sensors: &[Sensor], direction: UnitVector3<f64>) -> Result<impl Iterator<Item = (f64, f64)>, ProximityError> {
        let Self { assembly, translucent, offset } = *self;
        let rays = sensors.par_iter().map(move |&Sensor { point, normal }| {
            let reach = if normal.dot(&direction) > 0.0 { (Bound::Unbounded, Bound::Unbounded) } else { (Bound::Included(offset), Bound::Excluded(offset)) };
            (point + normal.into_inner() * offset.get(), direction, reach)
        });
        let shares = if translucent.is_empty() {
            Either::Left(occluded(assembly, rays)?.into_iter().map(|shaded| f64::from(!shaded)))
        } else {
            Either::Right(
                crossings(assembly, rays)?.into_iter().map(move |hits| hits.iter().map(|hit| translucent.get(&hit.element).map_or_default(|transmittance| transmittance.get())).product::<f64>()),
            )
        };
        Ok(shares.zip(sensors.iter().map(move |Sensor { normal, .. }| normal.dot(&direction).max(0.0))))
    }
}
