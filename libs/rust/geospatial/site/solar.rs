use core::range::Range;

use jiff::tz::Offset;
use jiff::{SignedDuration, Timestamp};
use nalgebra::{Unit, UnitQuaternion, UnitVector3, Vector3};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use solar_positioning::{ElevationTarget, Location, PreparedPositions, RefractionCorrection, SolarPosition, SolarPositions};
use uom::si::angle::{degree, radian};
use uom::si::f64::{Angle, Length, Ratio, TemperatureInterval, ThermodynamicTemperature};
use uom::si::length::meter;
use uom::si::ratio::ratio;
use uom::si::thermodynamic_temperature::{degree_celsius, kelvin};

use crate::{Place, SiteError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, derive_more::Display)]
pub enum Operation {
    #[display("standard atmosphere at {} m", _0.get::<meter>())]
    Atmosphere(Length),
    #[display("ΔT estimate at {_0}")]
    DeltaT(Timestamp),
    #[display("position at {_0}")]
    Position(Timestamp),
    #[display("search from {} to {}", _0.start, _0.end)]
    Search(Range<Timestamp>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Input {
    #[display("non-finite cell {_0}")]
    Cell(usize),
    #[display("non-finite edge {_0}")]
    Edge(usize),
    #[display("non-finite direction {_0}")]
    Direction(usize),
    #[display("negative or non-finite duration {_0}")]
    Duration(usize),
    #[display("non-finite cap")]
    Cap,
    #[display("non-positive step {_0}")]
    Step(SignedDuration),
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Refraction {
    Standard,
    Stated(RefractionCorrection),
}

#[derive(Debug, Clone, PartialEq, derive_more::AsRef)]
pub struct Sun {
    #[as_ref]
    place: Place,
    #[as_ref]
    refraction: Option<RefractionCorrection>,
    #[as_ref]
    delta_t: Option<SignedDuration>,
}

impl Sun {
    pub fn new(place: Place, refraction: Option<Refraction>, delta_t: Option<SignedDuration>) -> Result<Self, SiteError> {
        let elevation = *place.elevation;
        let refraction = refraction
            .map(|refraction| match refraction {
                Refraction::Standard => {
                    let sea = RefractionCorrection::standard();
                    let (temperature, pressure) = lapsed(ThermodynamicTemperature::new::<degree_celsius>(sea.temperature()), elevation);
                    RefractionCorrection::new(sea.pressure() * pressure.get::<ratio>(), temperature.get::<degree_celsius>()).map_err(positioning(Operation::Atmosphere(elevation)))
                }
                Refraction::Stated(correction) => Ok(correction),
            })
            .transpose()?;
        Ok(Self { place, refraction, delta_t })
    }

    pub fn position(&self, at: Timestamp) -> Result<(PreparedPositions, SolarPosition), SiteError> { self.prepared(at, self.delta_t(at)?).map_err(positioning(Operation::Position(at))) }

    pub fn observe(&self, prepared: &PreparedPositions) -> Result<SolarPosition, solar_positioning::Error> { prepared.at(self.location(), self.place.elevation.get::<meter>(), self.refraction) }

    fn prepared(&self, at: Timestamp, delta_t: f64) -> Result<(PreparedPositions, SolarPosition), solar_positioning::Error> {
        let prepared = SolarPositions::new().for_time(at, delta_t)?;
        self.observe(&prepared).map(|position| (prepared, position))
    }

    fn target(&self, angle: Angle) -> ElevationTarget { ElevationTarget { angle: angle.get::<degree>(), height: self.place.elevation.get::<meter>(), refraction: self.refraction } }

    fn location(&self) -> Location {
        let (longitude, latitude) = self.place.position.0.x_y();
        Location { latitude, longitude }
    }

    fn delta_t(&self, at: Timestamp) -> Result<f64, SiteError> {
        self.delta_t
            .map_or_else(|| solar_positioning::delta_t::estimate_from_civil_date(Offset::UTC.to_datetime(at).date()).map_err(positioning(Operation::DeltaT(at))), |stated| Ok(stated.as_secs_f64()))
    }
}

impl From<NEVec<Input>> for SiteError {
    fn from(value: NEVec<Input>) -> Self { Self::SolarInputs { inputs: value } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn direction(azimuth: Angle, altitude: Angle, north: UnitQuaternion<f64>) -> UnitVector3<f64> {
    let (east, northward) = azimuth.get::<radian>().sin_cos();
    let (height, run) = altitude.get::<radian>().sin_cos();
    north * Unit::new_unchecked(Vector3::new(run * east, run * northward, height))
}

#[must_use]
pub fn lapsed(temperature: ThermodynamicTemperature, rise: Length) -> (ThermodynamicTemperature, Ratio) {
    const LAPSE_RATE: f64 = 0.0065;
    const BAROMETRIC_EXPONENT: f64 = 5.25588;
    let fall = TemperatureInterval::new::<uom::si::temperature_interval::kelvin>(LAPSE_RATE * rise.get::<meter>());
    let lifted = temperature - fall;
    (lifted, Ratio::new::<ratio>((lifted.get::<kelvin>() / temperature.get::<kelvin>()).powf(BAROMETRIC_EXPONENT)))
}

pub fn at(interval: Range<Timestamp>, share: f64) -> Result<Timestamp, SiteError> {
    let elapsed = || interval.end.duration_since(interval.start);
    match share {
        0.0 => Ok(interval.start),
        0.5 => {
            let nanos = elapsed().as_nanos();
            Ok(interval.start.checked_add(SignedDuration::from_nanos_i128(nanos.midpoint(nanos.signum())))?)
        }
        1.0 => Ok(interval.end),
        _ => SignedDuration::try_from_secs_f64(elapsed().as_secs_f64() * share).and_then(|offset| interval.start.checked_add(offset)).map_err(SiteError::Time),
    }
}

const fn positioning(operation: Operation) -> impl Fn(solar_positioning::Error) -> SiteError + Copy { move |source| SiteError::Positioning { operation, source } }

fn finite(values: &[f64]) -> bool { values.iter().all(|value| value.is_finite()) }

fn refused<I>(inputs: I) -> Result<(), SiteError>
where I: IntoIterator<Item = Input> {
    inputs.try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>).map_or(Ok(()), |inputs| Err(inputs.into()))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod dome;
pub mod envelope;
pub mod events;
#[cfg(feature = "solar-exposure")]
pub mod exposure;
