#![feature(array_try_map, default_field_values, deref_patterns, float_conversions, integer_casts, mut_restriction, type_changing_struct_update)]

use core::marker::PhantomData;
use core::num::ParseIntError;
use core::range::Range;
use core::{fmt, iter};

use basin::RootError;
use grib::GribError;
use itertools::Itertools as _;
use jiff::tz::TimeZone;
use jiff::{SignedDuration, Timestamp, civil};
use nalgebra::Vector2;
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use rasm_site::solar::{Refraction, Sun};
use rasm_site::{Place, SiteError};
use thermalcomfort::environment::ScaleWindSpeedLogError;
use thermalcomfort::{Humidity, Temperature};
use uom::si::angle::radian;
use uom::si::f64::{Angle, HeatFluxDensity, Illuminance, Length, Luminance, Pressure, Ratio, ThermodynamicTemperature, Time, Velocity};
use uom::si::length::meter;
use uom::si::pressure::pascal;
use uom::si::ratio::ratio;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::velocity::meter_per_second;
use uom::si::{self, Quantity, SI};

use crate::series::length;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Ceiling {
    Height(Length),
    Unlimited,
    Cirroform,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Hour {
    pub interval: Range<Timestamp>,
    pub flags: Option<String> = None,
    pub dry_bulb: Option<ThermodynamicTemperature> = None,
    pub dew_point: Option<ThermodynamicTemperature> = None,
    pub relative_humidity: Option<Ratio> = None,
    pub pressure: Option<Pressure> = None,
    pub extraterrestrial_horizontal: Option<HeatFluxDensity> = None,
    pub extraterrestrial_normal: Option<HeatFluxDensity> = None,
    pub infrared: Option<HeatFluxDensity> = None,
    pub global_irradiance: Option<HeatFluxDensity> = None,
    pub direct_irradiance: Option<HeatFluxDensity> = None,
    pub diffuse_irradiance: Option<HeatFluxDensity> = None,
    pub global_illuminance: Option<Illuminance> = None,
    pub direct_illuminance: Option<Illuminance> = None,
    pub diffuse_illuminance: Option<Illuminance> = None,
    pub zenith_luminance: Option<Luminance> = None,
    pub wind_direction: Option<Angle> = None,
    pub wind_speed: Option<Velocity> = None,
    pub total_sky_cover: Option<Ratio> = None,
    pub opaque_sky_cover: Option<Ratio> = None,
    pub visibility: Option<Length> = None,
    pub ceiling: Option<Ceiling> = None,
    pub present_weather: Option<[u8; 9]> = None,
    pub precipitable_water: Option<Length> = None,
    pub aerosol_optical_depth: Option<Ratio> = None,
    pub snow_depth: Option<Length> = None,
    pub since_snowfall: Option<Time> = None,
    pub albedo: Option<Ratio> = None,
    pub precipitation: Option<Length> = None,
    pub precipitation_period: Option<Time> = None,
}

#[derive(Debug, Clone, PartialEq, derive_more::AsRef, derive_more::Into)]
pub struct Hours<S = Place> {
    #[as_ref]
    site: S,
    #[as_ref([Hour])]
    records: Vec<Hour>,
}

impl<S> Hours<S> {
    pub fn try_new(site: S, hours: Vec<Hour>) -> Result<Self, WeatherError> {
        macro_rules! values {
            ($hour:ident: $($field:ident),*) => {{
                let Hour { interval: _, flags: _, ceiling: _, present_weather: _, $($field),* } = $hour;
                [$($field.map(|quantity| quantity.value)),*]
            }};
        }
        refused(
            hours
                .iter()
                .enumerate()
                .flat_map(|(index, hour)| {
                    let values = values!(
                        hour: dry_bulb, dew_point, relative_humidity, pressure, extraterrestrial_horizontal, extraterrestrial_normal, infrared, global_irradiance, direct_irradiance,
                        diffuse_irradiance, global_illuminance, direct_illuminance, diffuse_illuminance, zenith_luminance, wind_direction, wind_speed, total_sky_cover, opaque_sky_cover,
                        visibility, precipitable_water, aerosol_optical_depth, snow_depth, since_snowfall, albedo, precipitation, precipitation_period
                    );
                    let height = match hour.ceiling {
                        Some(Ceiling::Height(height)) => Some(height.value),
                        None | Some(Ceiling::Unlimited | Ceiling::Cirroform) => None,
                    };
                    [
                        (hour.interval.is_empty() || index.checked_sub(1).and_then(|before| hours.get(before)).is_some_and(|before| hour.interval.start < before.interval.end))
                            .then_some(Refusal::Hour { index, defect: HourDefect::Interval }),
                        iter::chain(values, [height]).flatten().any(|value| !value.is_finite()).then_some(Refusal::Hour { index, defect: HourDefect::NonFinite }),
                        hour.present_weather.is_some_and(|digits| digits.iter().any(|&digit| digit > 9)).then_some(Refusal::Hour { index, defect: HourDefect::WeatherCode }),
                    ]
                })
                .flatten(),
        )
        .map(|()| Self { site, records: hours })
    }
}

impl Hours {
    pub fn lit(self, refraction: Option<Refraction>, delta_t: Option<SignedDuration>) -> Result<Hours<Sun>, SiteError> { Sun::new(self.site, refraction, delta_t).map(|site| Hours { site, ..self }) }
}

// --- [ERRORS] --------------------------------------------------------------------------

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

// --- [CALENDAR]

fn zone<S>(hours: &Hours<S>) -> &TimeZone
where S: AsRef<Place> {
    &hours.site.as_ref().zone
}

fn local<S>(hours: &Hours<S>, hour: &Hour) -> civil::DateTime
where S: AsRef<Place> {
    zone(hours).to_datetime(hour.interval.start)
}

fn redated(hour: Hour, zone: &TimeZone, year: i16) -> Result<Hour, jiff::Error> {
    let start = zone.to_timestamp(zone.to_datetime(hour.interval.start).with().year(year).build()?)?;
    Ok(Hour { interval: Range { start, end: start.checked_add(length(hour.interval))? }, ..hour })
}

// --- [CODECS]

fn temperature(value: ThermodynamicTemperature) -> Temperature { Temperature::from_kelvin(value.get::<kelvin>()) }

fn quantity(value: Temperature) -> ThermodynamicTemperature { ThermodynamicTemperature::new::<kelvin>(value.as_kelvin()) }

fn humidity(value: Ratio) -> Humidity { Humidity::from_ratio(value.get::<ratio>()) }

fn atmospheric(value: Pressure) -> thermalcomfort::Pressure { thermalcomfort::Pressure::from_pascals(value.get::<pascal>()) }

fn heading(direction: Angle) -> Vector2<f64> {
    let (east, north) = direction.get::<radian>().sin_cos();
    Vector2::new(east, north)
}

fn bearing(toward: Vector2<f64>) -> Angle { Angle::new::<radian>(toward.x.atan2(toward.y).rem_euclid(Angle::FULL_TURN.get::<radian>())) }

const fn measure<D>(value: f64) -> Quantity<D, SI<f64>, f64>
where D: si::Dimension + ?Sized {
    Quantity { dimension: PhantomData, units: PhantomData, value }
}

fn positive<D>(quantity: Quantity<D, SI<f64>, f64>) -> bool
where D: si::Dimension + ?Sized {
    quantity.value.is_normal() && quantity.value.is_sign_positive()
}

// --- [REFUSALS]

fn refused<I>(refusals: I) -> Result<(), WeatherError>
where I: IntoIterator<Item = Refusal> {
    refusals.try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>).map_or(Ok(()), |refusals| Err(refusals.into()))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod climate;
pub mod comfort;
mod completion;
pub mod design;
pub mod epw;
pub mod gridded;
mod series;
pub mod sky;
