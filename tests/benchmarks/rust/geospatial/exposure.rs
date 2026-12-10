use core::hash::Hasher as _;
use core::num::NonZero;
use std::collections::HashMap;

use nalgebra::{Isometry3, Point3, UnitQuaternion, UnitVector3, Vector3};
use ndarray::Array2;
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::SharedShape;
use rasm_bench::Xxh3;
use rasm_proximity::Assembly;
use rasm_solar_geometry::{Sensor, Sun, at, patches, position};
use rasm_weather::{Hour, Hours, Matrix, Sky, irradiance, matrix};
use typed_floats::tf64::PositiveFinite;
use uom::si::f64::{HeatFluxDensity, Time};
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::solid_angle::steradian;
use uom::si::time::hour;

use crate::observations::{ANNUAL_HOURS, EpwYear};
use crate::{Failure, Regime};

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Debug)]
struct Annual {
    hours: Hours<Sun>,
    diffuse_kwh: f64,
    direct_horizontal_kwh: f64,
    horizon_slope: f64,
    sunny_hours: usize,
}

impl Annual {
    fn new(regime: Regime) -> Result<Self, Failure> {
        let epw = EpwYear::new(regime);
        let parsed = epw.evaluate()?;
        epw.verify(&parsed)?;
        let hours = parsed.hours.lit(None, None)?;
        let sun: &Sun = hours.as_ref();
        let records: &[Hour] = hours.as_ref();
        let (diffuse_kwh, direct_horizontal_kwh, horizon_slope, sunny_hours) = records.iter().try_fold((0.0, 0.0, 0.0_f64, 0), |(diffuse, direct, slope, sunny), record| {
            let (_, solar) = position(sun, at(record.interval, 0.5)?)?;
            let elevation = solar.elevation_angle().to_radians();
            let dhi = record.diffuse_irradiance.ok_or(Failure::Oracle("annual diffuse fixture"))?.get::<watt_per_square_meter>();
            let dni = record.direct_irradiance.ok_or(Failure::Oracle("annual direct fixture"))?.get::<watt_per_square_meter>();
            let lit = dni > 0.0 && elevation > 0.0;
            Ok::<_, Failure>((diffuse + dhi / 1000.0, direct + dni * elevation.sin().max(0.0) / 1000.0, if lit { slope.max(elevation.tan().recip()) } else { slope }, sunny + usize::from(lit)))
        })?;
        Ok(Self { hours, diffuse_kwh, direct_horizontal_kwh, horizon_slope, sunny_hours })
    }
}

#[derive(Debug)]
pub(crate) struct AnnualDome {
    annual: Annual,
    subdivision: NonZero<u8>,
    regime: Regime,
}

impl AnnualDome {
    pub(crate) fn new(regime: Regime) -> Result<Self, Failure> {
        let subdivision = match regime {
            Regime::Easy => NonZero::<u8>::MIN,
            Regime::Hard => NonZero::<u8>::new(2).ok_or(Failure::Oracle("refined dome subdivision"))?,
        };
        Ok(Self { annual: Annual::new(regime)?, subdivision, regime })
    }

    pub(crate) fn evaluate(&self) -> Result<(Vec<(i64, Time)>, Matrix), Failure> {
        Ok(matrix(&self.annual.hours, Sky { subdivision: self.subdivision, .. }, |_, record| {
            Some(match self.regime {
                Regime::Easy => 0,
                Regime::Hard => record.interval.start.as_second(),
            })
        })?)
    }

    pub(crate) fn verify(&self, groups: &[(i64, Time)], sky: &Matrix) -> Result<u64, Failure> {
        let radiance: &Array2<f64> = sky.as_ref();
        let beam: &[(usize, UnitVector3<f64>, f64)] = sky.as_ref();
        let expected_columns = match self.regime {
            Regime::Easy => 1,
            Regime::Hard => ANNUAL_HOURS,
        };
        let total_hours = groups.iter().map(|(_, duration)| duration.get::<hour>()).sum::<f64>();
        let dome = patches(self.subdivision, UnitQuaternion::identity()).collect::<Vec<_>>();
        (radiance.dim() == (dome.len(), expected_columns) && groups.len() == expected_columns && (total_hours - 8760.0).abs() < 1.0e-9 && beam.len() == self.annual.sunny_hours)
            .then_some(())
            .ok_or(Failure::Oracle("annual Perez dome bins, hours and direct positions"))?;
        let diffuse_kwh = radiance
            .columns()
            .into_iter()
            .zip(groups)
            .map(|(column, (_, duration))| {
                column.iter().zip(&dome).skip(1).map(|(value, patch)| value * patch.direction.z * patch.solid_angle.get::<steradian>()).sum::<f64>() * duration.get::<hour>() / 1000.0
            })
            .sum::<f64>();
        let direct_kwh = beam.iter().map(|(column, direction, value)| value * direction.z * groups[*column].1.get::<hour>() / 1000.0).sum::<f64>();
        ((diffuse_kwh - self.annual.diffuse_kwh).abs() < 1.0e-7 && (direct_kwh - self.annual.direct_horizontal_kwh).abs() < 1.0e-7)
            .then_some(())
            .ok_or(Failure::Oracle("annual Perez radiance and direct-beam energy conservation (kWh/m²)"))?;
        let mut hasher = Xxh3::new();
        for value in radiance {
            (value.is_finite() && *value >= 0.0).then_some(()).ok_or(Failure::Oracle("nonnegative finite Perez radiance"))?;
            hasher.write(&(value * 1.0e6).round().to_le_bytes());
        }
        for (column, direction, value) in beam {
            hasher.write(&column.to_le_bytes());
            for component in direction.iter().chain(core::iter::once(value)) {
                hasher.write(&(component * 1.0e6).round().to_le_bytes());
            }
        }
        Ok(hasher.finish())
    }
}

#[derive(Debug)]
pub(crate) struct AnnualExposure {
    sky: Matrix,
    annual_kwh: f64,
    scene: Assembly,
    sensors: Vec<Sensor>,
    regime: Regime,
    offset: PositiveFinite,
}

impl AnnualExposure {
    pub(crate) fn new(regime: Regime, count: u32) -> Result<Self, Failure> {
        let annual = Annual::new(regime)?;
        let (_, sky) = matrix(&annual.hours, Sky { .. }, |_, _| Some(0))?;
        let span = 3.0_f64.mul_add(annual.horizon_slope, 200.0);
        let scene = Assembly::new(BvhBuildStrategy::default(), (regime == Regime::Hard).then(|| (Isometry3::translation(0.0, 0.0, 2.0), SharedShape::cuboid(span, span, 0.01))))
            .map_err(|errors| Failure::Assembly(format!("{errors:?}")))?;
        let sensors = (0..count)
            .map(|index| Sensor {
                point: Point3::new(f64::from(index % 250) * 0.4, f64::from(index / 250) * 0.4, if regime == Regime::Hard && index % 2 == 0 { 0.0 } else { 4.0 }),
                normal: Vector3::z_axis(),
            })
            .collect();
        Ok(Self { sky, annual_kwh: annual.diffuse_kwh + annual.direct_horizontal_kwh, scene, sensors, regime, offset: PositiveFinite::new(1.0e-6)? })
    }

    pub(crate) fn evaluate(&self) -> Result<Array2<HeatFluxDensity>, Failure> {
        irradiance(&self.sky, UnitQuaternion::identity(), &self.scene, &HashMap::new(), self.offset, &self.sensors)?.left().ok_or(Failure::Oracle("solar irradiance spectrum"))
    }

    pub(crate) fn verify(&self, received: &Array2<HeatFluxDensity>) -> Result<u64, Failure> {
        (received.dim() == (self.sensors.len(), 1)).then_some(()).ok_or(Failure::Oracle("annual irradiance sensor count"))?;
        let mut hasher = Xxh3::new();
        for (index, measured) in received.iter().enumerate() {
            let expected = if self.regime == Regime::Hard && index % 2 == 0 { 0.0 } else { self.annual_kwh };
            let energy = measured.get::<watt_per_square_meter>() * 8760.0 / 1000.0;
            ((energy - expected).abs() < 1.0e-6).then_some(()).ok_or(Failure::Oracle("annual open and fully screened irradiance integral (kWh/m²)"))?;
            hasher.write(&(energy * 1.0e6).round().to_le_bytes());
        }
        Ok(hasher.finish())
    }
}
