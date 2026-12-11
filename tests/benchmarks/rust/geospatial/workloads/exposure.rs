use core::f64::consts::PI;
use core::hash::Hasher as _;
use core::iter;
use core::num::NonZero;
use std::collections::HashMap;

use nalgebra::{Isometry3, Point3, UnitQuaternion, UnitVector3, Vector3};
use ndarray::Array2;
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::SharedShape;
use rasm_bench::assert_digest;
use rasm_proximity::Assembly;
use rasm_solar_geometry::{Sensor, Sun, at, patches, position};
use rasm_weather::{Hour, Hours, Matrix, Sky, irradiance, matrix};
use typed_floats::tf64::PositiveFinite;
use uom::si::f64::{HeatFluxDensity, Time};
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::ratio::ratio;
use uom::si::solid_angle::steradian;
use uom::si::time::hour;
use xxhash_rust::xxh3::Xxh3;

use super::observations::{ANNUAL_HOURS, EpwYear};
use super::{Failure, Oracle, Regime};

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Debug)]
struct AnnualReading {
    start: i64,
    diffuse: f64,
    beam: f64,
    ground: f64,
    direction: Vector3<f64>,
}

#[derive(Debug)]
struct Annual {
    hours: Hours<Sun>,
    readings: Vec<AnnualReading>,
}

impl Annual {
    fn new(regime: Regime) -> Result<Self, Failure> {
        let epw = EpwYear::new(regime);
        let parsed = epw.evaluate()?;
        epw.verify(&parsed)?;
        let hours = parsed.hours.lit(None, None)?;
        let sun: &Sun = hours.as_ref();
        let records: &[Hour] = hours.as_ref();
        let readings = records
            .iter()
            .map(|record| {
                let (_, solar) = position(sun, at(record.interval, 0.5)?)?;
                let (sin, cos) = solar.elevation_angle().to_radians().sin_cos();
                let (east, north) = solar.azimuth().to_radians().sin_cos();
                let diffuse = record.diffuse_irradiance.ok_or(Failure::Oracle(Oracle::AnnualDiffuse))?.get::<watt_per_square_meter>();
                let beam = record.direct_irradiance.ok_or(Failure::Oracle(Oracle::AnnualDirect))?.get::<watt_per_square_meter>();
                let reflectance = record.albedo.map_or(0.2, |value| value.get::<ratio>());
                let ground = beam.mul_add(sin.max(0.0), diffuse) * reflectance / PI;
                Ok(AnnualReading { start: record.interval.start.as_second(), diffuse, beam, ground, direction: Vector3::new(cos * east, cos * north, sin) })
            })
            .collect::<Result<Vec<_>, Failure>>()?;
        Ok(Self { hours, readings })
    }

    fn sunny(&self) -> impl Iterator<Item = (usize, &AnnualReading)> { self.readings.iter().enumerate().filter(|(_, reading)| reading.beam > 0.0 && reading.direction.z > 0.0) }

    fn energy(&self) -> f64 { self.readings.iter().map(|reading| reading.diffuse).sum::<f64>() / 1000.0 + self.sunny().map(|(_, reading)| reading.beam * reading.direction.z).sum::<f64>() / 1000.0 }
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
            Regime::Hard => NonZero::<u8>::new(2).ok_or(Failure::Oracle(Oracle::DomeSubdivision))?,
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
        let dome = patches(self.subdivision, UnitQuaternion::identity()).collect::<Vec<_>>();
        let count = 144 * usize::from(self.subdivision.get()).pow(2) + 2;
        (dome.len() == count && radiance.dim() == (count, expected_columns) && groups.len() == expected_columns && beam.len() == self.annual.sunny().count())
            .then_some(())
            .ok_or(Failure::Oracle(Oracle::PerezDomeBins))?;
        let expected_group = |index: usize| match self.regime {
            Regime::Easy => (0, 0, 8760.0),
            Regime::Hard => (index, self.annual.readings[index].start, 1.0),
        };
        for (index, (column, &(key, duration))) in radiance.columns().into_iter().zip(groups).enumerate() {
            let (_, expected_key, expected_duration) = expected_group(index);
            let diffuse = column.iter().zip(&dome).skip(1).map(|(value, patch)| value * patch.direction.z * patch.solid_angle.get::<steradian>()).sum::<f64>();
            let [expected_diffuse, expected_ground] = match self.regime {
                Regime::Easy => {
                    let annual_diffuse = self.annual.readings.iter().map(|reading| reading.diffuse).sum::<f64>();
                    let ground = self.annual.readings.iter().map(|reading| reading.ground).sum::<f64>();
                    [annual_diffuse, ground].map(|sum| sum / expected_duration)
                }
                Regime::Hard => [self.annual.readings[index].diffuse, self.annual.readings[index].ground],
            };
            (key == expected_key && (duration.get::<hour>() - expected_duration).abs() < 1.0e-9 && (diffuse - expected_diffuse).abs() < 1.0e-7 && (column[0] - expected_ground).abs() < 1.0e-7)
                .then_some(())
                .ok_or(Failure::Oracle(Oracle::PerezEnergy))?;
        }
        for (&(column, direction, value), (index, expected)) in iter::zip(beam, self.annual.sunny()) {
            let (expected_column, _, expected_duration) = expected_group(index);
            (column == expected_column && (direction.into_inner() - expected.direction).norm() < 1.0e-12 && value.mul_add(expected_duration, -expected.beam).abs() < 1.0e-7)
                .then_some(())
                .ok_or(Failure::Oracle(Oracle::PerezBeam))?;
        }
        let mut hasher = Xxh3::new();
        for value in radiance {
            (value.is_finite() && *value >= 0.0).then_some(()).ok_or(Failure::Oracle(Oracle::PerezRadiance))?;
            hasher.write(&(value * 1.0e6).round().to_le_bytes());
        }
        for (column, direction, value) in beam {
            hasher.write(&column.to_le_bytes());
            for component in direction.iter().chain(iter::once(value)) {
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
        let horizon_slope = annual.sunny().map(|(_, reading)| reading.direction.xy().norm() / reading.direction.z).fold(0.0_f64, f64::max);
        let span = 3.0_f64.mul_add(horizon_slope, 200.0);
        let blocker = match regime {
            Regime::Easy => None,
            Regime::Hard => Some((Isometry3::translation(0.0, 0.0, 2.0), SharedShape::cuboid(span, span, 0.01))),
        };
        let scene = Assembly::new(BvhBuildStrategy::default(), blocker).map_err(Failure::Assembly)?;
        let sensors = (0..count)
            .map(|index| Sensor {
                point: Point3::new(
                    f64::from(index % 250) * 0.4,
                    f64::from(index / 250) * 0.4,
                    match regime {
                        Regime::Hard if index % 2 == 0 => 0.0,
                        Regime::Easy | Regime::Hard => 4.0,
                    },
                ),
                normal: Vector3::z_axis(),
            })
            .collect();
        Ok(Self { sky, annual_kwh: annual.energy(), scene, sensors, regime, offset: PositiveFinite::new(1.0e-6)? })
    }

    pub(crate) fn evaluate(&self) -> Result<Array2<HeatFluxDensity>, Failure> {
        irradiance(&self.sky, UnitQuaternion::identity(), &self.scene, &HashMap::new(), self.offset, &self.sensors)?.left().ok_or(Failure::Oracle(Oracle::IrradianceSpectrum))
    }

    pub(crate) fn verify(&self, received: &Array2<HeatFluxDensity>) -> Result<u64, Failure> {
        (received.dim() == (self.sensors.len(), 1)).then_some(()).ok_or(Failure::Oracle(Oracle::IrradianceCount))?;
        let mut hasher = Xxh3::new();
        let mut oracle = Xxh3::new();
        for (sensor, measured) in iter::zip(&self.sensors, received) {
            let expected = match self.regime {
                Regime::Hard if sensor.point.z < 2.0 => 0.0,
                Regime::Easy | Regime::Hard => self.annual_kwh,
            };
            let energy = measured.get::<watt_per_square_meter>() * 8760.0 / 1000.0;
            ((energy - expected).abs() < 1.0e-6).then_some(()).ok_or(Failure::Oracle(Oracle::IrradianceIntegral))?;
            hasher.write(&(energy * 1.0e3).round().to_le_bytes());
            oracle.write(&(expected * 1.0e3).round().to_le_bytes());
        }
        let digest = hasher.finish();
        assert_digest(oracle.finish(), digest)?;
        Ok(digest)
    }
}
