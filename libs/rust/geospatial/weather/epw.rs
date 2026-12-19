use core::marker::PhantomData;
use core::num::NonZero;
use core::range::{Range, RangeInclusive};
use core::str::FromStr;
use core::{fmt, iter};
use std::io;

use csv::{ReaderBuilder, StringRecord, WriterBuilder};
use itertools::{Either, Itertools as _};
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
    Angle, AvailableEnergy, Frequency, HeatFluxDensity, Illuminance, Length, Luminance, MassDensity, Pressure, Ratio, SpecificHeatCapacity, TemperatureInterval, ThermalConductivity,
    ThermodynamicTemperature, Time, Velocity,
};
use uom::si::frequency::cycle_per_hour;
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::illuminance::lux;
use uom::si::length::{centimeter, kilometer, meter, millimeter};
use uom::si::luminance::candela_per_square_meter;
use uom::si::mass_density::kilogram_per_cubic_meter;
use uom::si::pressure::pascal;
use uom::si::ratio::{part_per_thousand, percent, ratio};
use uom::si::specific_heat_capacity::joule_per_kilogram_kelvin;
use uom::si::thermal_conductivity::watt_per_meter_kelvin;
use uom::si::thermodynamic_temperature::degree_celsius;
use uom::si::velocity::meter_per_second;
use uom::si::{temperature_interval, time};
use validated::Validated;

use crate::design::{self, Design};
use crate::series::{aligned, length, runs};
use crate::{Ceiling, Hour, HourDefect, Hours, Malformed, Record, Refusal, WeatherError, redated, refused};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, derive_more::Display)]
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

pub(crate) trait Column {
    type Quantity: Copy + PartialEq;
    const MISSING: f64 = f64::INFINITY;
    fn quantity(value: f64) -> Self::Quantity;
    fn value(quantity: Self::Quantity) -> f64;
}

// --- [MODELS] --------------------------------------------------------------------------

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
    #[serde_as(as = "Stated<Depth, 0>")]
    pub depth: Length,
    #[serde_as(as = "Option<Stated<Conductivity, 0>>")]
    pub conductivity: Option<ThermalConductivity>,
    #[serde_as(as = "Option<Stated<Density, 0>>")]
    pub density: Option<MassDensity>,
    #[serde_as(as = "Option<Stated<SpecificHeat, 0>>")]
    pub specific_heat: Option<SpecificHeatCapacity>,
    #[serde_as(as = "[Stated<Temperature, 2>; 12]")]
    pub monthly: [ThermodynamicTemperature; 12],
}

#[serde_with::apply(
    Option<ThermodynamicTemperature> => #[serde_as(as = "Coded<Temperature, 1>")],
    Option<HeatFluxDensity> => #[serde_as(as = "Coded<Irradiance, 0>")],
    Option<Illuminance> => #[serde_as(as = "Coded<Daylight, 0>")],
)]
#[serde_with::serde_as]
#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
struct Row {
    year: i16,
    month: i8,
    day: i8,
    hour: i8,
    minute: i8,
    flags: Option<String>,
    dry_bulb: Option<ThermodynamicTemperature>,
    dew_point: Option<ThermodynamicTemperature>,
    #[serde_as(as = "Coded<Humidity, 0>")]
    relative_humidity: Option<Ratio>,
    #[serde_as(as = "Coded<Barometric, 0>")]
    pressure: Option<Pressure>,
    extraterrestrial_horizontal: Option<HeatFluxDensity>,
    extraterrestrial_normal: Option<HeatFluxDensity>,
    infrared: Option<HeatFluxDensity>,
    global_irradiance: Option<HeatFluxDensity>,
    direct_irradiance: Option<HeatFluxDensity>,
    diffuse_irradiance: Option<HeatFluxDensity>,
    global_illuminance: Option<Illuminance>,
    direct_illuminance: Option<Illuminance>,
    diffuse_illuminance: Option<Illuminance>,
    #[serde_as(as = "Coded<Zenith, 0>")]
    zenith_luminance: Option<Luminance>,
    #[serde_as(as = "Coded<Direction, 0>")]
    wind_direction: Option<Angle>,
    #[serde_as(as = "Coded<Speed, 1>")]
    wind_speed: Option<Velocity>,
    #[serde_as(as = "Coded<Cover, 0>")]
    total_sky_cover: Option<Ratio>,
    #[serde_as(as = "Coded<Cover, 0>")]
    opaque_sky_cover: Option<Ratio>,
    #[serde_as(as = "Coded<Visibility, 1>")]
    visibility: Option<Length>,
    #[serde_as(as = "Ceilings")]
    ceiling: Option<Ceiling>,
    observation: Option<i8>,
    present_weather: String,
    #[serde_as(as = "Coded<Water, 0>")]
    precipitable_water: Option<Length>,
    #[serde_as(as = "Coded<Aerosol, 4>")]
    aerosol_optical_depth: Option<Ratio>,
    #[serde_as(as = "Coded<Snow, 0>")]
    snow_depth: Option<Length>,
    #[serde_as(as = "Coded<Days, 0>")]
    since_snowfall: Option<Time>,
    #[serde_as(as = "Coded<Albedo, 3>")]
    albedo: Option<Ratio>,
    #[serde_as(as = "Coded<Water, 1>")]
    precipitation: Option<Length>,
    #[serde_as(as = "Coded<Accumulation, 1>")]
    precipitation_period: Option<Time>,
}

struct Coded<C, const DECIMALS: usize>(PhantomData<C>);

pub(crate) struct Stated<C, const DECIMALS: usize>(PhantomData<C>);

struct Ceilings;

macro_rules! columns {
    ($($column:ident($quantity:ty, $unit:ty $(, $missing:expr $(, per $scale:expr)?)?);)*) => {$(
        pub(crate) struct $column;

        impl Column for $column {
            type Quantity = $quantity;
            $(const MISSING: f64 = $missing;)?
            fn quantity(value: f64) -> $quantity { <$quantity>::new::<$unit>(value $($(/ $scale)?)?) }
            fn value(quantity: $quantity) -> f64 { quantity.get::<$unit>() $($(* $scale)?)? }
        }
    )*};
}

columns! {
    Temperature(ThermodynamicTemperature, degree_celsius, 99.9);
    Humidity(Ratio, percent, 999.0);
    Barometric(Pressure, pascal, 999_999.0);
    Irradiance(HeatFluxDensity, watt_per_square_meter, 9999.0);
    Daylight(Illuminance, lux, 999_900.0);
    Zenith(Luminance, candela_per_square_meter, 9999.0);
    Direction(Angle, degree, 999.0);
    Speed(Velocity, meter_per_second, 999.0);
    Cover(Ratio, ratio, 99.0, per 10.0);
    Visibility(Length, kilometer, 9999.0);
    Water(Length, millimeter, 999.0);
    Aerosol(Ratio, ratio, 0.999);
    Snow(Length, centimeter, 999.0);
    Days(Time, time::day, 99.0);
    Albedo(Ratio, ratio, 999.0);
    Accumulation(Time, time::hour, 99.0);
    Depth(Length, meter);
    Conductivity(ThermalConductivity, watt_per_meter_kelvin);
    Density(MassDensity, kilogram_per_cubic_meter);
    SpecificHeat(SpecificHeatCapacity, joule_per_kilogram_kelvin);
    Interval(TemperatureInterval, temperature_interval::degree_celsius);
    MoistureRatio(Ratio, part_per_thousand);
    Enthalpy(AvailableEnergy, kilojoule_per_kilogram);
    Shielding(Frequency, cycle_per_hour);
    Elapsed(Time, time::hour);
}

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
        let exact = (DECIMALS..=f64::DIGITS.strict_cast::<usize>()).map(|places| format!("{value:.places$}")).find(|text| text.parse().is_ok_and(|stated| C::quantity(stated) == *source));
        serializer.serialize_str(&exact.unwrap_or_else(|| value.to_string()))
    }
}

impl<'de> DeserializeAs<'de, Option<Ceiling>> for Ceilings {
    fn deserialize_as<D>(deserializer: D) -> Result<Option<Ceiling>, D::Error>
    where D: Deserializer<'de> {
        Option::<f64>::deserialize(deserializer).map(|stated| {
            let code = stated?;
            CEILINGS.iter().find(|&&(threshold, _)| code >= f64::from(threshold)).map_or_else(|| Some(Ceiling::Height(Depth::quantity(code))), |&(_, ceiling)| ceiling)
        })
    }
}

impl SerializeAs<Option<Ceiling>> for Ceilings {
    fn serialize_as<S>(source: &Option<Ceiling>, serializer: S) -> Result<S::Ok, S::Error>
    where S: Serializer {
        match source {
            Some(Ceiling::Height(height)) => Stated::<Depth, 0>::serialize_as(height, serializer),
            None | Some(Ceiling::Cirroform | Ceiling::Unlimited) => CEILINGS.iter().find(|(_, ceiling)| ceiling == source).map(|(code, _)| code).serialize(serializer),
        }
    }
}

// --- [TABLES] --------------------------------------------------------------------------

const CEILINGS: [(u32, Option<Ceiling>); 3] = [(99_999, None), (88_888, Some(Ceiling::Cirroform)), (77_777, Some(Ceiling::Unlimited))];

// --- [OPERATIONS] ----------------------------------------------------------------------

macro_rules! transferred {
    ($record:ident { $($set:tt)* } from $source:ident) => {
        transferred!($record { $($set)* } from $source:
            dry_bulb, dew_point, relative_humidity, pressure, extraterrestrial_horizontal, extraterrestrial_normal, infrared, global_irradiance, direct_irradiance, diffuse_irradiance,
            global_illuminance, direct_illuminance, diffuse_illuminance, zenith_luminance, wind_direction, wind_speed, total_sky_cover, opaque_sky_cover, visibility, ceiling,
            precipitable_water, aerosol_optical_depth, snow_depth, since_snowfall, albedo, precipitation, precipitation_period
        )
    };
    ($record:ident { $($set:tt)* } from $source:ident: $($field:ident),*) => {
        $record { $($set)* $($field: $source.$field),* }
    };
}

pub fn read<R>(reader: R) -> Result<Epw, WeatherError>
where R: io::Read {
    fn header<T, F>(headers: &[(Keyword, StringRecord)], keyword: Keyword, decode: F) -> Validated<T, (Record, Malformed)>
    where F: FnOnce(&StringRecord, &StringRecord) -> Result<T, Malformed> {
        Validated::from(
            headers
                .iter()
                .find(|&&(stated, _)| stated == keyword)
                .ok_or(Malformed::Absent)
                .and_then(|(_, line)| {
                    let mut record = line.clone();
                    record.trim();
                    decode(line, &record)
                })
                .map_err(|malformed| (Record::Header(keyword), malformed)),
        )
    }

    fn repeated<T>(record: &StringRecord, preceding: usize) -> Result<impl Iterator<Item = T>, csv::Error>
    where T: DeserializeOwned {
        record.iter().skip(preceding).collect::<StringRecord>().deserialize::<Vec<Option<T>>>(None).map(|stated| stated.into_iter().flatten())
    }

    let (headers, rows): (Vec<_>, Vec<_>) = ReaderBuilder::new().has_headers(false).flexible(true).from_reader(reader).byte_records().process_results(|lines| {
        lines.partition_map(|record| {
            let position = record.position().cloned();
            let mut record = StringRecord::from_byte_record_lossy(record);
            record.set_position(position);
            match record.get(0).map(|first| Keyword::deserialize(value::StrDeserializer::<value::Error>::new(first.trim()))) {
                Some(Ok(keyword)) => Either::Left((keyword, record)),
                None | Some(Err(value::Error { .. })) => Either::Right(record),
            }
        })
    })?;
    let location = header(&headers, Keyword::Location, |_, record| {
        let (_, station, position, zone, elevation) = record.deserialize::<(IgnoredAny, Station, Position, f64, Elevation)>(None)?;
        Ok((station, position, Offset::try_from(SignedDuration::try_from_secs_f64(Time::new::<time::hour>(zone).get::<time::second>())?)?, elevation))
    });
    let data = header(&headers, Keyword::DataPeriods, |_, record| {
        let (_, _, per_hour, _, weekday) = record.deserialize::<(IgnoredAny, IgnoredAny, NonZero<u8>, IgnoredAny, &str)>(None)?;
        Ok((per_hour, named(BrokenDownTime::weekday, "%a", Term::Weekday, weekday)?))
    });
    let hour = location.iter().next().zip(data.iter().next()).map(|(&(_, _, offset, _), &(per_hour, _))| {
        let span = SignedDuration::from_hours(1).div_f64(f64::from(per_hour.get()));
        move |row: Row| -> Result<Hour, Malformed> {
            let elapsed = match per_hour {
                NonZero::<u8>::MIN => span,
                _ => SignedDuration::from_mins(i64::from(row.minute)),
            };
            let end = offset.to_timestamp(civil::DateTime::new(row.year, row.month, row.day, row.hour.saturating_sub(1), 0, 0, 0)?.checked_add(elapsed)?)?;
            Ok(transferred!(Hour {
                interval: Range { start: end.checked_sub(span)?, end },
                present_weather: row
                    .present_weather
                    .trim_matches(|stated: char| stated.is_whitespace() || matches!(stated, '\'' | '"'))
                    .bytes()
                    .map(|code| code.checked_sub(b'0').unwrap_or(9).min(9))
                    .collect_array::<9>()
                    .filter(|_| row.observation == Some(0)),
                flags: row.flags,
            } from row))
        }
    });
    let design = header(&headers, Keyword::DesignConditions, |_, record| Ok(design::decode(&record.iter().skip(1).collect())?));
    let periods = header(&headers, Keyword::Periods, |_, record| {
        Ok(repeated::<(String, Kind, Day, Day)>(record, 2)?.map(|(name, kind, start, last)| Period { name, kind, days: RangeInclusive { start, last } }).collect_vec())
    });
    let ground = header(&headers, Keyword::GroundTemperatures, |_, record| Ok(repeated::<Ground>(record, 2)?.collect_vec()));
    let calendar = header(&headers, Keyword::Holidays, |_, record| {
        let (_, _, start, last) = record.deserialize::<(IgnoredAny, IgnoredAny, &str, &str)>(None)?;
        let saving = match start.trim_start_matches('0') {
            "" => None,
            _ => Some(RangeInclusive { start: start.parse()?, last: last.parse()? }),
        };
        Ok((saving, repeated::<(String, Day)>(record, 5)?.collect_vec()))
    });
    let comment = |stated| header(&headers, stated, |line, _| Ok(line.iter().skip(1).join(",")));
    let comments = comment(Keyword::FirstComment).map2(comment(Keyword::SecondComment), |first, second| [first, second]);
    let decoded = rows
        .into_iter()
        .filter_map(|mut record| {
            record.trim();
            record
                .deserialize::<Row>(None)
                .map_err(Malformed::Csv)
                .and_then(|row| hour.as_ref().map(|hour| hour(row)).transpose())
                .map_err(|malformed| (Record::Row(record.position().map_or_default(csv::Position::line)), malformed))
                .transpose()
        })
        .collect::<Validated<Vec<Hour>, _>>();
    let (((station, position, offset, elevation), design, periods, ground), (daylight_saving, holidays), comments, ((_, weekday), records)) = location
        .map4(design, periods, ground, |location, design, periods, ground| (location, design, periods, ground))
        .map4(calendar, comments, data.map2(decoded, |data, records| (data, records)), |stated, calendar, comments, series| (stated, calendar, comments, series))
        .ok()?;
    let zone = TimeZone::fixed(offset);
    let discontinuous = runs(&records).nth(1).is_some();
    let (years, records) = match discontinuous.then_some(()) {
        None => (None, records),
        Some(()) => {
            let years = records.iter().map(|record| zone.to_datetime(record.interval.end).checked_sub(SignedDuration::from_mins(1)).map(civil::DateTime::year)).collect::<Result<Vec<_>, _>>()?;
            let start = |record: &Hour| zone.to_datetime(record.interval.start);
            let within = |record: &Hour| {
                let local = start(record);
                (local.month(), local.day(), local.time())
            };
            let cycles = records
                .chunk_by(|earlier, later| within(earlier) <= within(later))
                .scan(None, |previous: &mut Option<i16>, cycle| {
                    let first = previous.map_or_else(|| start(&cycle[0]).year(), |year| year + 1);
                    let leap = cycle.iter().any(|record| matches!(within(record), (2, 29, _)));
                    let year = (first..=civil::Date::MAX.year()).find(|&year| !leap || civil::Date::new(year, 2, 29).is_ok()).unwrap_or(first);
                    *previous = Some(year);
                    Some((year, cycle.len()))
                })
                .collect_vec();
            let normalized =
                iter::zip(records, cycles.into_iter().flat_map(|(year, count)| iter::repeat_n(year, count))).map(|(record, year)| redated(record, &zone, year)).collect::<Result<Vec<_>, _>>()?;
            (Some(years), normalized)
        }
    };
    Ok(Epw { station, design, periods, ground, daylight_saving, holidays, comments, weekday, years, hours: Hours::try_new(Place { position, elevation, zone }, records)? })
}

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
    let dated = series.iter().map(|record| offset.to_datetime(record.interval.end).checked_sub(minute)).collect::<Result<Vec<_>, _>>()?;
    let year = |index, before: civil::DateTime| years.as_ref().and_then(|stated| stated.get(index).copied()).unwrap_or_else(|| before.year());
    let spanning_years = matches!(runs(series).exactly_one(), Ok(([first, .., last], _))
        if offset.to_datetime(first.interval.start).year() != offset.to_datetime(last.interval.start).year());
    let date = |(index, &before): (usize, &civil::DateTime)| {
        let (month, day) = (before.month(), before.day());
        spanning_years.then(|| year(index, before)).map_or_else(|| format!("{month:>2}/{day:>2}"), |year| format!("{month}/{day}/{year}"))
    };
    let located = (place.position.latitude(), place.position.longitude(), Time::new::<time::second>(f64::from(offset.seconds())), *place.elevation);
    let mut output = WriterBuilder::new().has_headers(false).flexible(true).from_writer(writer);
    output.serialize((Keyword::Location, station, SerializeAsWrap::<_, (Stated<Direction, 2>, Stated<Direction, 2>, Stated<Elapsed, 1>, Stated<Depth, 1>)>::new(&located)))?;
    output.serialize((Keyword::DesignConditions, design::encode(design.as_ref())))?;
    output.serialize((Keyword::Periods, periods.len(), periods.iter().map(|Period { name, kind, days }| (name, kind, days.start, days.last)).collect_vec()))?;
    output.serialize((Keyword::GroundTemperatures, ground.len(), ground))?;
    let leap = ["No", "Yes"][usize::from(dated.iter().any(|stated| (stated.month(), stated.day()) == (2, 29)))];
    output.serialize((Keyword::Holidays, leap, saving.unwrap_or([Day::Ordinal(0); 2]), holidays.len(), holidays))?;
    output.serialize((Keyword::FirstComment, first_comment))?;
    output.serialize((Keyword::SecondComment, second_comment))?;
    let opening = civil::Date::ZERO.nth_weekday(1, *weekday)?.strftime("%A").to_string();
    let period = (dated.first().map(|start| date((0, start))), dated.last().map(|last| date((dated.len() - 1, last))));
    output.serialize((Keyword::DataPeriods, 1, hour.as_mins() / step.as_mins(), "Data", opening, period))?;
    iter::zip(series, dated).enumerate().try_for_each(|(index, (record, before))| {
        output.serialize(transferred!(Row {
            year: year(index, before),
            month: before.month(),
            day: before.day(),
            hour: before.hour() + 1,
            minute: before.minute() + 1,
            flags: record.flags.clone(),
            observation: Some(record.present_weather.map_or(9, |_| 0)),
            present_weather: record.present_weather.unwrap_or([9; 9]).iter().join(""),
        } from record))
    })?;
    output.flush().map_err(|source| WeatherError::Csv(source.into()))
}

fn named<T>(field: fn(&BrokenDownTime) -> Option<T>, format: &str, term: Term, token: &str) -> Result<T, Malformed> {
    field(&strtime::parse(format, token.get(..3).unwrap_or(token))?).ok_or_else(|| Malformed::Day { text: token.to_owned(), term })
}
