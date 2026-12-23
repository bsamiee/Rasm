use core::fmt;
use core::num::ParseIntError;

use basin::RootError;
use grib::GribError;
use itertools::Itertools as _;
use jiff::{SignedDuration, Timestamp};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use rasm_site::SiteError;
use thermalcomfort::environment::ScaleWindSpeedLogError;
use uom::si::f64::{Length, Pressure, Ratio, ThermodynamicTemperature, Velocity};
use uom::si::length::meter;
use uom::si::pressure::pascal;
use uom::si::ratio::ratio;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::velocity::meter_per_second;

use crate::epw;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum HourDefect {
    #[display("spans an empty or reversed interval or starts before the previous hour ends")]
    Interval,
    #[display("holds a non-finite quantity")]
    NonFinite,
    #[display("holds a present weather digit above 9")]
    WeatherCode,
    #[display("lacks a value the operation reads")]
    Incomplete,
    #[display("spans an interval unequal to the first, dividing no hour or ending between steps")]
    Step,
}

#[derive(Debug, Clone, Copy, PartialEq, thiserror::Error)]
pub enum Refusal {
    #[error("hour {index} {defect}")]
    Hour { index: usize, defect: HourDefect },
    #[error("step {step} is not positive or leaves a remainder of the run from {start}")]
    Resolution { start: Timestamp, step: SignedDuration },
    #[error("series states the one valid time {0} and no duration")]
    Instant(Timestamp),
    #[error("quantile {} lies outside 0 to 1", .0.get::<ratio>())]
    Quantile(Ratio),
    #[error("running mean alpha {0} lies outside 0 to 1")]
    Alpha(f64),
    #[error("degree-day base {} K is not finite", .0.get::<kelvin>())]
    Base(ThermodynamicTemperature),
    #[error("wind rose speed edges are not positive and strictly rising")]
    Edges,
    #[error("wind speed {} m/s is negative or not finite", .0.get::<meter_per_second>())]
    Speed(Velocity),
    #[error("height {} m is not positive and finite", .0.get::<meter>())]
    Height(Length),
    #[error("power-law exponent {exponent} lies outside 0 to 1 or boundary layer {} m is not positive", .thickness.get::<meter>())]
    Terrain { exponent: f64, thickness: Length },
    #[error("roughness {} m or displacement {} m is not finite", .roughness.get::<meter>(), .displacement.get::<meter>())]
    Logarithmic { roughness: Length, displacement: Length },
    #[error("dry bulb {} K, relative humidity {} or pressure {} Pa lies outside the psychrometric range", .dry_bulb.get::<kelvin>(), .relative_humidity.get::<ratio>(), .pressure.get::<pascal>())]
    Psychrometric { dry_bulb: ThermodynamicTemperature, relative_humidity: Ratio, pressure: Pressure },
    #[error("typical year takes every month, month {0} holds no hours")]
    Typical(i8),
    #[error("{stated} stated years for {hours} hours")]
    Years { stated: usize, hours: usize },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Record {
    #[display("header {_0}")]
    Header(epw::Keyword),
    #[display("row {_0}")]
    Row(u64),
    #[display("message {message} of file {file}")]
    Message { file: usize, message: usize },
}

#[derive(Debug, thiserror::Error)]
pub enum Malformed {
    #[error(transparent)]
    Csv(#[from] csv::Error),
    #[error(transparent)]
    Time(#[from] jiff::Error),
    #[error(transparent)]
    Grib(#[from] GribError),
    #[error("GRIB decode: {}", .0.iter().format("; "))]
    Decode(NEVec<GribError>),
    #[error("{text} names no {term}")]
    Day { text: String, term: epw::Term },
    #[error("{text} names no ordinal day")]
    Ordinal { text: String, source: ParseIntError },
    #[error("required record is absent")]
    Absent,
    #[error("message states no valid time")]
    Undated,
    #[error("field lies on no grid template this reader samples, or on fewer than two points along an axis")]
    Grid,
    #[error("cannot project the grid: {0}")]
    Projection(&'static str),
    #[error("site lies outside the lattice")]
    Outside,
}

#[derive(Debug, thiserror::Error)]
pub enum WeatherError {
    #[error("refused {}", .refusals.iter().format(", "))]
    Refused { refusals: NEVec<Refusal> },
    #[error("malformed records{}", fmt::from_fn(|formatter| .records.iter().try_for_each(|(record, malformed)| write!(formatter, "\n{record}: {malformed}"))))]
    Records { records: NEVec<(Record, Malformed)> },
    #[error(transparent)]
    Csv(#[from] csv::Error),
    #[error(transparent)]
    Grib(#[from] GribError),
    #[error(transparent)]
    Wind(#[from] ScaleWindSpeedLogError),
    #[error(transparent)]
    Site(#[from] SiteError),
    #[error(transparent)]
    Time(#[from] jiff::Error),
    #[error(transparent)]
    Root(#[from] RootError<!>),
}

impl From<NEVec<Refusal>> for WeatherError {
    fn from(value: NEVec<Refusal>) -> Self { Self::Refused { refusals: value } }
}

impl From<NEVec<(Record, Malformed)>> for WeatherError {
    fn from(value: NEVec<(Record, Malformed)>) -> Self { Self::Records { records: value } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn refused<I>(refusals: I) -> Result<(), WeatherError>
where I: IntoIterator<Item = Refusal> {
    refusals.try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>).map_or(Ok(()), |refusals| Err(refusals.into()))
}
