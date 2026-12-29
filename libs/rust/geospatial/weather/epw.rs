use core::marker::PhantomData;
use core::num::NonZero;
use core::range::{Range, RangeInclusive};
use core::str::FromStr;
use core::{fmt, iter};
use std::collections::HashMap;
use std::io::{self, Write as _};

use csv::{ByteRecord, ReaderBuilder, StringRecord, WriterBuilder};
use either::Either;
use itertools::Itertools as _;
use jiff::fmt::strtime::{self, BrokenDownTime};
use jiff::tz::{Offset, TimeZone};
use jiff::{SignedDuration, civil};
use rasm_site::{Elevation, Place, Position};
use serde::de::{DeserializeOwned, IgnoredAny, value};
use serde::ser::Error as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_with::ser::SerializeAsWrap;
use serde_with::{DeserializeAs, DeserializeFromStr, SerializeAs, serde_as};
use uom::si::angle::degree;
use uom::si::available_energy::kilojoule_per_kilogram;
use uom::si::f64::{
    Angle, AvailableEnergy, Frequency, Illuminance, Length, Luminance, MassDensity, Pressure, RadiantExposure, Ratio, SpecificHeatCapacity, TemperatureInterval, ThermalConductivity,
    ThermodynamicTemperature, Time, Velocity,
};
use uom::si::frequency::cycle_per_hour;
use uom::si::illuminance::lux;
use uom::si::length::{centimeter, kilometer, meter, millimeter};
use uom::si::luminance::candela_per_square_meter;
use uom::si::mass_density::kilogram_per_cubic_meter;
use uom::si::pressure::pascal;
use uom::si::radiant_exposure::watt_hour_per_square_meter;
use uom::si::ratio::{part_per_thousand, percent, ratio};
use uom::si::specific_heat_capacity::joule_per_kilogram_kelvin;
use uom::si::thermal_conductivity::watt_per_meter_kelvin;
use uom::si::thermodynamic_temperature::degree_celsius;
use uom::si::velocity::meter_per_second;
use uom::si::{temperature_interval, time};
use validated::Validated;

use crate::design::{self, Design};
use crate::errors::refused;
use crate::series::{aligned, length, redated, runs};
use crate::{Ceiling, Hour, HourDefect, Hours, Malformed, Record, Refusal, WeatherError};

// --- [VALUES] --------------------------------------------------------------------------

const CEILINGS: [(u32, Option<Ceiling>); 3] = [(99_999, None), (88_888, Some(Ceiling::Cirroform)), (77_777, Some(Ceiling::Unlimited))];

// --- [TYPES] ---------------------------------------------------------------------------

// --- [HEADERS]

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, derive_more::Display)]
#[display("{}", fmt::from_fn(|formatter| self.serialize(formatter)))]
pub enum Keyword {
    #[serde(rename = "LOCATION")]
    Location,
    #[serde(rename = "DESIGN CONDITIONS")]
    DesignConditions,
    #[serde(rename = "TYPICAL/EXTREME PERIODS")]
    Periods,
    #[serde(rename = "GROUND TEMPERATURES")]
    GroundTemperatures,
    #[serde(rename = "HOLIDAYS/DAYLIGHT SAVINGS", alias = "HOLIDAYS/DAYLIGHT SAVING")]
    Holidays,
    #[serde(rename = "COMMENTS 1")]
    FirstComment,
    #[serde(rename = "COMMENTS 2")]
    SecondComment,
    #[serde(rename = "DATA PERIODS")]
    DataPeriods,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Kind {
    Typical,
    Extreme,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Term {
    Rank,
    Weekday,
    Month,
    Day,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, DeserializeFromStr)]
pub enum Day {
    Date { month: i8, day: i8 },
    Ordinal(i16),
    Weekday { nth: i8, weekday: civil::Weekday, month: i8 },
}

impl Day {
    pub fn date(self, year: i16) -> Result<civil::Date, jiff::Error> {
        match self {
            Self::Date { month, day } => civil::Date::new(year, month, day),
            Self::Ordinal(day) => civil::Date::new(year, 1, 1)?.with().day_of_year_no_leap(day).build(),
            Self::Weekday { nth, weekday, month } => civil::Date::new(year, month, 1)?.nth_weekday_of_month(nth, weekday),
        }
    }

    fn checked(self) -> Result<Self, Malformed> {
        const LEAP_YEAR: i16 = 2000;
        match self {
            Self::Date { .. } | Self::Ordinal(_) => Ok(self.date(LEAP_YEAR).map(|_| self)?),
            Self::Weekday { nth: -1 | 1..=5, month, .. } => Ok(civil::Date::new(LEAP_YEAR, month, 1).map(|_| self)?),
            Self::Weekday { nth, .. } => Err(Malformed::Day { text: nth.to_string(), term: Term::Rank }),
        }
    }
}

impl FromStr for Day {
    type Err = Malformed;

    fn from_str(s: &str) -> Result<Self, Malformed> {
        let tokens = s.split(['/', ':', '-']).flat_map(str::split_whitespace).filter(|token| !["in", "of"].iter().any(|word| token.eq_ignore_ascii_case(word))).collect_vec();
        let month_named = |token: &str| named(BrokenDownTime::month, "%b", Term::Month, token);
        let weekday_named = |token: &str| named(BrokenDownTime::weekday, "%a", Term::Weekday, token);
        let unnamed = |text: &str, term| Malformed::Day { text: text.to_owned(), term };
        match *tokens {
            [ordinal] => ordinal.parse().map(Self::Ordinal).map_err(|source| Malformed::Ordinal { text: ordinal.to_owned(), source }),
            [first, second] if let Ok(day) = second.parse() => first.parse().or_else(|_| month_named(first)).map(|month| Self::Date { month, day }),
            [first, second] if let Ok(day) = first.parse() => month_named(second).map(|month| Self::Date { month, day }),
            [rank, first, second] if let Ok(nth) = rank.eq_ignore_ascii_case("last").then_some(-1).map_or_else(|| rank.trim_end_matches(char::is_alphabetic).parse(), Ok) => {
                let (weekday, named_month) = weekday_named(first).map(|weekday| (weekday, second)).or_else(|_| weekday_named(second).map(|weekday| (weekday, first)))?;
                month_named(named_month).map(|month| Self::Weekday { nth, weekday, month })
            }
            [rank, _, _] => Err(unnamed(rank, Term::Rank)),
            _ => Err(unnamed(s, Term::Day)),
        }
        .and_then(Self::checked)
    }
}

impl Serialize for Day {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where S: Serializer {
        match *self {
            Self::Date { month, day } => serializer.collect_str(&format_args!("{month}/{day:>2}")),
            Self::Ordinal(ordinal) => serializer.collect_str(&ordinal),
            Self::Weekday { nth, weekday, month } => {
                let first = civil::Date::ZERO.with().month(month).build().and_then(|start| start.nth_weekday_of_month(1, weekday)).map_err(S::Error::custom)?;
                let rule = first.strftime("%A in %B");
                match nth {
                    -1 => serializer.collect_str(&format_args!("Last {rule}")),
                    _ => serializer.collect_str(&format_args!("{nth} {rule}")),
                }
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Epw {
    pub station: Station,
    pub design: Option<Design>,
    pub periods: Vec<Period>,
    pub ground: Vec<Ground>,
    pub daylight_saving: Option<RangeInclusive<Day>>,
    pub holidays: Vec<(String, Day)>,
    pub comments: [String; 2],
    pub weekday: civil::Weekday,
    pub years: Option<Vec<i16>>,
    pub hours: Hours,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Station {
    pub city: String,
    pub region: String,
    pub country: String,
    pub source: String,
    pub wmo: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Period {
    pub name: String,
    pub kind: Kind,
    pub days: RangeInclusive<Day>,
}

#[serde_as]
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Ground {
    #[serde_as(as = "Stated<meter>")]
    pub depth: Length,
    #[serde_as(as = "Option<Stated<watt_per_meter_kelvin>>")]
    pub conductivity: Option<ThermalConductivity>,
    #[serde_as(as = "Option<Stated<kilogram_per_cubic_meter>>")]
    pub density: Option<MassDensity>,
    #[serde_as(as = "Option<Stated<joule_per_kilogram_kelvin>>")]
    pub specific_heat: Option<SpecificHeatCapacity>,
    #[serde_as(as = "[Stated<degree_celsius, 2>; 12]")]
    pub monthly: [ThermodynamicTemperature; 12],
}

// --- [OBSERVATIONS]

macro_rules! observations {
    ($($field:ident: $value:ty => $codec:literal $(=> $conversion:ident)?),* $(,)?) => {
        #[serde_as]
        #[derive(Default, Serialize, Deserialize)]
        #[serde(default)]
        struct Row<F = Option<String>> {
            year: i16,
            month: i8,
            day: i8,
            hour: i8,
            minute: i8,
            flags: F,
            $(#[serde_as(as = $codec)] $field: $value,)*
        }

        impl Row {
            fn hour(self, offset: Offset, span: SignedDuration) -> Result<Hour, Malformed> {
                let duration = Time::new::<time::second>(span.as_secs_f64());
                let minute = match span {
                    hour if hour == SignedDuration::from_hours(1) => 59,
                    _ => self.minute.saturating_sub(1),
                };
                let last = civil::DateTime::new(self.year, self.month, self.day, self.hour.saturating_sub(1), minute, 0, 0)?;
                let end = offset.to_timestamp(last.checked_add(SignedDuration::from_mins(1))?)?;
                Ok(Hour {
                    interval: Range { start: end.checked_sub(span)?, end },
                    flags: self.flags,
                    $($field: observations!(@read self.$field, duration $(, $conversion)?),)*
                })
            }
        }

        impl<'flags> Row<Option<&'flags str>> {
            fn at(hour: &'flags Hour, year: i16, local: civil::DateTime, span: SignedDuration) -> Self {
                let duration = Time::new::<time::second>(span.as_secs_f64());
                Self {
                    year,
                    month: local.month(),
                    day: local.day(),
                    hour: local.hour() + 1,
                    minute: local.minute() + span.as_mins().strict_cast::<i8>(),
                    flags: hour.flags.as_deref(),
                    $($field: observations!(@write hour.$field, duration $(, $conversion)?),)*
                }
            }
        }
    };
    (@read $value:expr, $duration:ident) => { $value };
    (@read $value:expr, $duration:ident, radiation) => { $value.map(|exposure| exposure / $duration) };
    (@read $value:expr, $duration:ident, weather) => { $value.1.filter(|_| $value.0 == Some(0)) };
    (@write $value:expr, $duration:ident) => { $value };
    (@write $value:expr, $duration:ident, radiation) => { $value.map(|flux| flux * $duration) };
    (@write $value:expr, $duration:ident, weather) => { (Some($value.map_or(9, |_| 0)), $value) };
}

observations! {
    dry_bulb: Option<ThermodynamicTemperature> => "Coded<degree_celsius, 1>",
    dew_point: Option<ThermodynamicTemperature> => "Coded<degree_celsius, 1>",
    relative_humidity: Option<Ratio> => "Coded<percent>",
    pressure: Option<Pressure> => "Coded<pascal>",
    extraterrestrial_horizontal: Option<RadiantExposure> => "Coded<watt_hour_per_square_meter>" => radiation,
    extraterrestrial_normal: Option<RadiantExposure> => "Coded<watt_hour_per_square_meter>" => radiation,
    infrared: Option<RadiantExposure> => "Coded<watt_hour_per_square_meter>" => radiation,
    global_irradiance: Option<RadiantExposure> => "Coded<watt_hour_per_square_meter>" => radiation,
    direct_irradiance: Option<RadiantExposure> => "Coded<watt_hour_per_square_meter>" => radiation,
    diffuse_irradiance: Option<RadiantExposure> => "Coded<watt_hour_per_square_meter>" => radiation,
    global_illuminance: Option<Illuminance> => "Coded<lux>",
    direct_illuminance: Option<Illuminance> => "Coded<lux>",
    diffuse_illuminance: Option<Illuminance> => "Coded<lux>",
    zenith_luminance: Option<Luminance> => "Coded<candela_per_square_meter>",
    wind_direction: Option<Angle> => "Coded<degree>",
    wind_speed: Option<Velocity> => "Coded<meter_per_second, 1>",
    total_sky_cover: Option<Ratio> => "Coded<Cover>",
    opaque_sky_cover: Option<Ratio> => "Coded<Cover>",
    visibility: Option<Length> => "Coded<kilometer, 1>",
    ceiling: Option<Ceiling> => "Ceilings",
    present_weather: (Option<i8>, Option<[u8; 9]>) => "(_, WeatherCodes)" => weather,
    precipitable_water: Option<Length> => "Coded<millimeter>",
    aerosol_optical_depth: Option<Ratio> => "Coded<Aerosol, 4>",
    snow_depth: Option<Length> => "Coded<centimeter>",
    since_snowfall: Option<Time> => "Coded<time::day>",
    albedo: Option<Ratio> => "Coded<ratio, 3>",
    precipitation: Option<Length> => "Coded<millimeter, 1>",
    precipitation_period: Option<Time> => "Coded<time::hour, 1>",
}

// --- [COLUMN_CODECS]

pub(crate) trait Column {
    type Quantity: Copy + PartialEq;
    const MISSING: f64 = f64::INFINITY;
    fn quantity(value: f64) -> Self::Quantity;
    fn value(quantity: Self::Quantity) -> f64;
}

struct Cover;
struct Aerosol;

macro_rules! column {
    ($unit:ty, $quantity:ty $(, $missing:expr)?) => { column!($unit => $unit, $quantity $(, $missing)?); };
    ($column:ty => $unit:ty, $quantity:ty $(, $missing:expr $(, per $scale:expr)?)?) => {
        impl Column for $column {
            type Quantity = $quantity;
            $(const MISSING: f64 = $missing;)?
            fn quantity(value: f64) -> $quantity { <$quantity>::new::<$unit>(value $($(/ $scale)?)?) }
            fn value(quantity: $quantity) -> f64 { quantity.get::<$unit>() $($(* $scale)?)? }
        }
    };
}

column!(degree_celsius, ThermodynamicTemperature, 99.9);
column!(percent, Ratio, 999.0);
column!(pascal, Pressure, 999_999.0);
column!(watt_hour_per_square_meter, RadiantExposure, 9999.0);
column!(lux, Illuminance, 999_900.0);
column!(candela_per_square_meter, Luminance, 9999.0);
column!(degree, Angle, 999.0);
column!(meter_per_second, Velocity, 999.0);
column!(Cover => ratio, Ratio, 99.0, per 10.0);
column!(kilometer, Length, 9999.0);
column!(millimeter, Length, 999.0);
column!(Aerosol => ratio, Ratio, 0.999);
column!(centimeter, Length, 999.0);
column!(time::day, Time, 99.0);
column!(ratio, Ratio, 999.0);
column!(time::hour, Time, 99.0);
column!(meter, Length);
column!(watt_per_meter_kelvin, ThermalConductivity);
column!(kilogram_per_cubic_meter, MassDensity);
column!(joule_per_kilogram_kelvin, SpecificHeatCapacity);
column!(temperature_interval::degree_celsius, TemperatureInterval);
column!(part_per_thousand, Ratio);
column!(kilojoule_per_kilogram, AvailableEnergy);
column!(cycle_per_hour, Frequency);

struct Coded<C, const DECIMALS: usize = 0>(PhantomData<C>);

impl<'de, C, const DECIMALS: usize> DeserializeAs<'de, Option<C::Quantity>> for Coded<C, DECIMALS>
where C: Column
{
    fn deserialize_as<D>(deserializer: D) -> Result<Option<C::Quantity>, D::Error>
    where D: Deserializer<'de> {
        Option::<f64>::deserialize(deserializer).map(|value| value.filter(|&stated| stated < C::MISSING).map(C::quantity))
    }
}

impl<C, const DECIMALS: usize> SerializeAs<Option<C::Quantity>> for Coded<C, DECIMALS>
where C: Column
{
    fn serialize_as<S>(source: &Option<C::Quantity>, serializer: S) -> Result<S::Ok, S::Error>
    where S: Serializer {
        match source {
            Some(quantity) => Stated::<C, DECIMALS>::serialize_as(quantity, serializer),
            None => serializer.collect_str(&format_args!("{:.DECIMALS$}", C::MISSING)),
        }
    }
}

pub(crate) struct Stated<C, const DECIMALS: usize = 0>(PhantomData<C>);

impl<'de, C, const DECIMALS: usize> DeserializeAs<'de, C::Quantity> for Stated<C, DECIMALS>
where C: Column
{
    fn deserialize_as<D>(deserializer: D) -> Result<C::Quantity, D::Error>
    where D: Deserializer<'de> {
        f64::deserialize(deserializer).map(C::quantity)
    }
}

impl<C, const DECIMALS: usize> SerializeAs<C::Quantity> for Stated<C, DECIMALS>
where C: Column
{
    fn serialize_as<S>(source: &C::Quantity, serializer: S) -> Result<S::Ok, S::Error>
    where S: Serializer {
        let value = C::value(*source);
        let digits = f64::DIGITS.strict_cast::<usize>();
        let mut buffer = [0; f64::MAX_10_EXP.strict_cast::<usize>() + f64::DIGITS.strict_cast::<usize>() + 3];
        let capacity = buffer.len();
        let length = (DECIMALS..=digits)
            .map(|places| {
                let mut available = &mut buffer[..];
                write!(available, "{value:.places$}").map_err(S::Error::custom)?;
                let length = capacity - available.len();
                let exact = str::from_utf8(&buffer[..length]).map_err(S::Error::custom)?.parse().map_err(S::Error::custom)?;
                Ok::<_, S::Error>((C::quantity(exact) == *source).then_some(length))
            })
            .process_results(|mut lengths| lengths.find_map(core::convert::identity))?;
        match length {
            Some(length) => serializer.serialize_str(str::from_utf8(&buffer[..length]).map_err(S::Error::custom)?),
            None => serializer.collect_str(&value),
        }
    }
}

struct Ceilings;

impl<'de> DeserializeAs<'de, Option<Ceiling>> for Ceilings {
    fn deserialize_as<D>(deserializer: D) -> Result<Option<Ceiling>, D::Error>
    where D: Deserializer<'de> {
        Option::<f64>::deserialize(deserializer).map(|stated| {
            let code = stated?;
            CEILINGS.iter().find(|&&(threshold, _)| code >= f64::from(threshold)).map_or_else(|| Some(Ceiling::Height(meter::quantity(code))), |&(_, ceiling)| ceiling)
        })
    }
}

impl SerializeAs<Option<Ceiling>> for Ceilings {
    fn serialize_as<S>(source: &Option<Ceiling>, serializer: S) -> Result<S::Ok, S::Error>
    where S: Serializer {
        match source {
            Some(Ceiling::Height(height)) => Stated::<meter>::serialize_as(height, serializer),
            None | Some(Ceiling::Cirroform | Ceiling::Unlimited) => CEILINGS.iter().find(|(_, ceiling)| ceiling == source).map(|(code, _)| code).serialize(serializer),
        }
    }
}

struct WeatherCodes;

impl<'de> DeserializeAs<'de, Option<[u8; 9]>> for WeatherCodes {
    fn deserialize_as<D>(deserializer: D) -> Result<Option<[u8; 9]>, D::Error>
    where D: Deserializer<'de> {
        <&str>::deserialize(deserializer)
            .map(|stated| stated.trim_matches(|code: char| code.is_whitespace() || matches!(code, '\'' | '"')).bytes().map(|code| code.checked_sub(b'0').unwrap_or(9).min(9)).collect_array())
    }
}

impl SerializeAs<Option<[u8; 9]>> for WeatherCodes {
    fn serialize_as<S>(source: &Option<[u8; 9]>, serializer: S) -> Result<S::Ok, S::Error>
    where S: Serializer {
        serializer.collect_str(&source.unwrap_or([9; 9]).iter().format(""))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

pub fn read<R>(reader: R) -> Result<Epw, WeatherError>
where R: io::Read {
    fn classify(record: &StringRecord, trimmed: &mut StringRecord) -> Either<(Keyword, StringRecord), (Record, Result<Row, csv::Error>)> {
        let kind = match record.get(0).map(|first| Keyword::deserialize(value::StrDeserializer::<value::Error>::new(first.trim()))) {
            Some(Ok(kind)) => Some(kind),
            None | Some(Err(_)) => None,
        };
        let fields = match kind {
            Some(Keyword::FirstComment | Keyword::SecondComment) => record,
            _ if record.iter().any(|field| field.trim().len() != field.len()) => {
                trimmed.clear();
                trimmed.set_position(record.position().cloned());
                record.iter().map(str::trim).for_each(|field| trimmed.push_field(field));
                trimmed
            }
            None | Some(Keyword::Location | Keyword::DesignConditions | Keyword::Periods | Keyword::GroundTemperatures | Keyword::Holidays | Keyword::DataPeriods) => record,
        };
        match kind {
            Some(kind) => Either::Left((kind, fields.clone())),
            None => Either::Right((Record::Row(record.position().map_or_default(csv::Position::line)), fields.deserialize(None))),
        }
    }

    fn header<T>(headers: &HashMap<Keyword, StringRecord>, keyword: Keyword, decode: impl FnOnce(&StringRecord) -> Result<T, Malformed>) -> Validated<T, (Record, Malformed)> {
        Validated::from(headers.get(&keyword).ok_or(Malformed::Absent).and_then(decode).map_err(|malformed| (Record::Header(keyword), malformed)))
    }

    fn repeated<T>(record: &StringRecord, preceding: usize) -> Result<impl Iterator<Item = T>, csv::Error>
    where T: DeserializeOwned {
        trailing(record, preceding).deserialize::<Vec<Option<T>>>(None).map(|stated| stated.into_iter().flatten())
    }

    let mut reader = ReaderBuilder::new().has_headers(false).flexible(true).from_reader(reader);
    let (mut buffer, mut trimmed) = (None::<ByteRecord>, StringRecord::new());
    let mut lines = iter::from_fn(move || {
        let mut bytes = buffer.take().unwrap_or_default();
        match reader.read_byte_record(&mut bytes) {
            Ok(false) => None,
            Err(source) => Some(Err(source)),
            Ok(true) => {
                let position = bytes.position().cloned();
                let mut record = StringRecord::from_byte_record_lossy(bytes);
                record.set_position(position);
                let line = classify(&record, &mut trimmed);
                _ = buffer.insert(record.into_byte_record());
                Some(Ok(line))
            }
        }
    });
    let (mut headers, mut leading_rows) = (HashMap::new(), Vec::new());
    lines
        .find_map(|line| match line {
            Err(source) => Some(Err(source)),
            Ok(Either::Right(row)) => {
                leading_rows.push(row);
                None
            }
            Ok(Either::Left((kind, header))) => {
                headers.entry(kind).or_insert(header);
                [Keyword::Location, Keyword::DataPeriods].iter().all(|required| headers.contains_key(required)).then_some(Ok(()))
            }
        })
        .transpose()?;

    let location = header(&headers, Keyword::Location, |record| {
        let (_, station, position, zone, elevation) = record.deserialize::<(IgnoredAny, Station, Position, f64, Elevation)>(None)?;
        Ok((station, position, Offset::try_from(SignedDuration::try_from_secs_f64(Time::new::<time::hour>(zone).get::<time::second>())?)?, elevation))
    });
    let data = header(&headers, Keyword::DataPeriods, |record| {
        let (_, _, per_hour, _, weekday) = record.deserialize::<(IgnoredAny, IgnoredAny, NonZero<u8>, IgnoredAny, &str)>(None)?;
        let stated_year = record.iter().skip(5).take(2).filter_map(|date| date.split('/').nth(2)).any(|year| year.parse::<i16>().is_ok());
        Ok((per_hour, named(BrokenDownTime::weekday, "%a", Term::Weekday, weekday)?, stated_year))
    });
    let hour = location.iter().next().zip(data.iter().next()).map(|(&(_, _, offset, _), &(per_hour, ..))| {
        let span = SignedDuration::from_hours(1) / i32::from(per_hour.get());
        move |row: Row| row.hour(offset, span)
    });
    let observation = |(record, row)| {
        let decoded = match (row, &hour) {
            (Ok(row), Some(hour)) => hour(row).map(Some),
            (Ok(_), None) => Ok(None),
            (Err(source), _) => Err(Malformed::Csv(source)),
        };
        decoded.map_err(|malformed| (record, malformed)).transpose()
    };
    let decoded = lines.process_results(|lines| {
        let rows = lines.filter_map(|line| match line {
            Either::Right(row) => Some(row),
            Either::Left((kind, header)) => {
                headers.entry(kind).or_insert(header);
                None
            }
        });
        iter::chain(leading_rows, rows).filter_map(observation).collect::<Validated<Vec<Hour>, _>>()
    })?;

    let design = header(&headers, Keyword::DesignConditions, |record| Ok(design::decode(&trailing(record, 1))?));
    let periods = header(&headers, Keyword::Periods, |record| {
        Ok(repeated::<(String, Kind, Day, Day)>(record, 2)?.map(|(name, kind, start, last)| Period { name, kind, days: RangeInclusive { start, last } }).collect_vec())
    });
    let ground = header(&headers, Keyword::GroundTemperatures, |record| Ok(repeated::<Ground>(record, 2)?.collect_vec()));
    let calendar = header(&headers, Keyword::Holidays, |record| {
        let (_, _, start, last) = record.deserialize::<(IgnoredAny, IgnoredAny, &str, &str)>(None)?;
        let saving = match start.trim_start_matches('0') {
            "" => None,
            _ => Some(RangeInclusive { start: start.parse()?, last: last.parse()? }),
        };
        Ok((saving, repeated::<(String, Day)>(record, 5)?.collect_vec()))
    });
    let comment = |stated| header(&headers, stated, |line| Ok(line.iter().skip(1).join(",")));
    let comments = comment(Keyword::FirstComment).map2(comment(Keyword::SecondComment), |first, second| [first, second]);
    let (((station, position, offset, elevation), design, periods, ground), (daylight_saving, holidays), comments, ((_, weekday, stated_year), mut records)) = location
        .map4(design, periods, ground, |location, design, periods, ground| (location, design, periods, ground))
        .map4(calendar, comments, data.map2(decoded, |data, records| (data, records)), |stated, calendar, comments, series| (stated, calendar, comments, series))
        .ok()?;

    let zone = TimeZone::fixed(offset);
    let start = |record: &Hour| offset.to_datetime(record.interval.start);
    let within = |record: &Hour| {
        let local = start(record);
        (local.month(), local.day(), local.time())
    };
    let years = (!stated_year && runs(&records).nth(1).is_some())
        .then(|| -> Result<_, jiff::Error> {
            let years = records.iter().map(|record| start(record).year()).collect_vec();
            records.chunk_by_mut(|earlier, later| within(earlier) <= within(later)).try_fold(None, |previous: Option<i16>, cycle| {
                let first = previous.map_or_else(|| start(&cycle[0]).year(), |year| year + 1);
                let leap = cycle.iter().any(|record| matches!(within(record), (2, 29, _)));
                let year = (first..=civil::Date::MAX.year()).find(|&year| !leap || civil::Date::new(year, 2, 29).is_ok()).unwrap_or(first);
                cycle.iter_mut().try_for_each(|record| {
                    record.interval = redated(record.interval, &zone, year)?;
                    Ok::<_, jiff::Error>(())
                })?;
                Ok::<_, jiff::Error>(Some(year))
            })?;
            Ok(years)
        })
        .transpose()?;
    Ok(Epw { station, design, periods, ground, daylight_saving, holidays, comments, weekday, years, hours: Hours::try_new(Place { position, elevation, zone }, records)? })
}

fn named<T>(field: fn(&BrokenDownTime) -> Option<T>, format: &str, term: Term, token: &str) -> Result<T, Malformed> {
    field(&strtime::parse(format, token.get(..3).unwrap_or(token))?).ok_or_else(|| Malformed::Day { text: token.to_owned(), term })
}

fn trailing(record: &StringRecord, preceding: usize) -> StringRecord {
    let mut trailing = record.iter().skip(preceding).collect::<StringRecord>();
    trailing.set_position(record.position().cloned());
    trailing
}

// --- [ENCODING]

pub fn write<W>(epw: &Epw, writer: W) -> Result<(), WeatherError>
where W: io::Write {
    let Epw { station, design, periods, ground, daylight_saving, holidays, comments: [first_comment, second_comment], weekday, years, hours } = epw;
    let place: &Place = hours.as_ref();
    let offset = place.zone.to_fixed_offset()?;
    let series: &[Hour] = hours.as_ref();
    let hour = SignedDuration::from_hours(1);
    let minute = SignedDuration::from_mins(1);
    let step = series.first().map_or(hour, |record| length(record.interval));
    refused((!aligned(hour, step) || !aligned(step, minute)).then_some(Refusal::Hour { index: 0, defect: HourDefect::Step }))?;
    refused(
        series
            .iter()
            .positions(|record| length(record.interval) != step || !aligned(offset.to_datetime(record.interval.end).time().duration_since(civil::Time::midnight()), step))
            .map(|index| Refusal::Hour { index, defect: HourDefect::Step }),
    )?;
    let saving = daylight_saving.map(|saving| [saving.start, saving.last]);
    iter::chain(
        periods.iter().flat_map(|period| [period.days.start, period.days.last]).map(|day| (Keyword::Periods, day)),
        saving.into_iter().flatten().chain(holidays.iter().map(|&(_, day)| day)).map(|day| (Keyword::Holidays, day)),
    )
    .map(|(keyword, day)| day.checked().map_err(|malformed| (Record::Header(keyword), malformed)))
    .collect::<Validated<Vec<_>, _>>()
    .ok()?;
    refused(years.as_ref().filter(|years| years.len() != series.len()).map(|years| Refusal::Years { stated: years.len(), hours: series.len() }))?;

    let dated = |record: &Hour| offset.to_datetime(record.interval.start);
    let source_year = |index, before: civil::DateTime| years.as_ref().and_then(|stated| stated.get(index).copied()).unwrap_or_else(|| before.year());
    let dated_period = years.is_none() && (runs(series).nth(1).is_some() || matches!(series, [first, .., last] if dated(first).year() != dated(last).year()));
    let date = |before: civil::DateTime| {
        let (month, day) = (before.month(), before.day());
        match before.year() {
            year if dated_period => format!("{month}/{day}/{year}"),
            _ => format!("{month:>2}/{day:>2}"),
        }
    };
    let located = (place.position.latitude(), place.position.longitude(), Time::new::<time::second>(f64::from(offset.seconds())), *place.elevation);
    let mut output = WriterBuilder::new().has_headers(false).flexible(true).from_writer(writer);

    output.serialize((Keyword::Location, station, SerializeAsWrap::<_, (Stated<degree, 2>, Stated<degree, 2>, Stated<time::hour, 1>, Stated<meter, 1>)>::new(&located)))?;
    output.serialize((Keyword::DesignConditions, design::Encoded(design.as_ref())))?;
    output.serialize((Keyword::Periods, periods.len(), periods.iter().map(|Period { name, kind, days }| (name, kind, days.start, days.last)).collect_vec()))?;
    output.serialize((Keyword::GroundTemperatures, ground.len(), ground))?;
    let leap = ["No", "Yes"][usize::from(series.iter().map(dated).any(|stated| (stated.month(), stated.day()) == (2, 29)))];
    output.serialize((Keyword::Holidays, leap, saving.unwrap_or([Day::Ordinal(0); 2]), holidays.len(), holidays))?;
    output.serialize((Keyword::FirstComment, first_comment))?;
    output.serialize((Keyword::SecondComment, second_comment))?;
    let opening = civil::Date::ZERO.nth_weekday(1, *weekday)?.strftime("%A").to_string();
    let period = (series.first().map(dated).map(date), series.last().map(dated).map(date));
    output.serialize((Keyword::DataPeriods, 1, hour.as_mins() / step.as_mins(), "Data", opening, period))?;

    series.iter().enumerate().try_for_each(|(index, record)| {
        let local = dated(record);
        output.serialize(Row::at(record, source_year(index, local), local, step))
    })?;
    output.flush().map_err(|source| WeatherError::Csv(source.into()))
}
