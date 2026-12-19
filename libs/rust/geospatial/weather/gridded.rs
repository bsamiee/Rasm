use core::cmp::Reverse;
use core::range::Range;
use core::{iter, mem};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::io;

use grib::codetables::grib2::Table4_4;
use grib::def::grib2::table::StatisticalProcessType;
use grib::def::grib2::template::param_set::{DateTime, EnsembleForecast, Statistical, StatisticalProcess, TimeRange};
use grib::def::grib2::template::{Template3_0, Template3_1, Template3_10, Template3_20, Template3_30, Template3_40, Template3_41, Template4_0, Template4_1, Template4_8, Template4_11};
use grib::def::grib2::{GridDefinitionTemplate, ProductDefinitionTemplate};
use grib::{Grib2Read, Grib2SubmessageDecoder, GridDefinition, SubMessage};
use itertools::Itertools as _;
use jiff::tz::Offset;
use jiff::{Span, Timestamp, civil};
use nalgebra::{Rotation2, Vector2};
use nonempty_collections::nev;
use rasm_site::Place;
use uom::ConstZero as _;
use uom::si::acceleration::{meter_per_second_squared, standard_gravity};
use uom::si::angle::degree;
use uom::si::f64::{Acceleration, Angle, HeatFluxDensity, Length, Pressure, Ratio, ThermodynamicTemperature, Time, Velocity};
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::length::{meter, millimeter};
use uom::si::pressure::pascal;
use uom::si::ratio::percent;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;
use uom::si::velocity::meter_per_second;

use self::grids::{geographic, projected, rotated};
use crate::series::{bearing, heading, length};
use crate::{Hour, Hours, Malformed, Record, Refusal, WeatherError};

mod grids;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
enum Field {
    DryBulb,
    DewPoint,
    RelativeHumidity,
    Pressure,
    Infrared,
    GlobalIrradiance,
    DirectHorizontal,
    WindDirection,
    WindSpeed,
    Eastward,
    Northward,
    TotalSkyCover,
    Visibility,
    PrecipitableWater,
    SnowDepth,
    Albedo,
    Precipitation,
    PrecipitationRate,
    Orography,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const RESOLUTION: f64 = 1.0e-6;
const GRID_RELATIVE: u8 = 0b0000_1000;
const AVERAGE: StatisticalProcessType = StatisticalProcessType(0);
const ACCUMULATION: StatisticalProcessType = StatisticalProcessType(1);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Sampled {
    pub surface: Option<Length>,
    pub members: BTreeMap<Option<u8>, Hours>,
}

#[derive(Clone, Copy)]
struct Cell<C> {
    corners: [C; 4],
    weights: [f64; 4],
    rotation: Option<Rotation2<f64>>,
}

impl Cell<(usize, usize)> {
    fn new(([south, north], row): ([usize; 2], f64), ([west, east], column): ([usize; 2], f64), rotation: Option<Rotation2<f64>>) -> Self {
        let corners = [(south, west), (south, east), (north, west), (north, east)];
        let weights = [(1.0 - row) * (1.0 - column), (1.0 - row) * column, row * (1.0 - column), row * column];
        Self { corners, weights, rotation }
    }
}

impl Cell<usize> {
    fn sample(&self, values: &[f64], field: Field) -> Vector2<f64> {
        let samples = iter::zip(self.corners, self.weights).filter(|&(_, weight)| weight > 0.0).map(|(corner, weight)| (values[corner], weight));
        let scalar = || {
            let mut active = samples.clone();
            let origin = active.next().map_or(0.0, |(value, _)| value);
            active.fold(origin, |sum, (value, weight)| (value - origin).mul_add(weight, sum))
        };
        match field {
            Field::WindDirection => samples.map(|(degrees, weight)| heading(Angle::new::<degree>(degrees)) * weight).sum(),
            Field::Eastward | Field::Northward => {
                let axis = Vector2::ith(usize::from(field == Field::Northward), 1.0);
                self.rotation.map_or(axis, |rotation| rotation * axis) * scalar()
            }
            Field::DryBulb
            | Field::DewPoint
            | Field::RelativeHumidity
            | Field::Pressure
            | Field::Infrared
            | Field::GlobalIrradiance
            | Field::DirectHorizontal
            | Field::WindSpeed
            | Field::TotalSkyCover
            | Field::Visibility
            | Field::PrecipitableWater
            | Field::SnowDepth
            | Field::Albedo
            | Field::Precipitation
            | Field::PrecipitationRate
            | Field::Orography => Vector2::new(scalar(), 0.0),
        }
    }
}

struct SamplingGrid {
    sites: Vec<Cell<usize>>,
    skips: Vec<usize>,
}

#[derive(Clone, Copy)]
struct Reading {
    field: Field,
    reference: Timestamp,
    interval: Range<Timestamp>,
    process: Option<StatisticalProcessType>,
    value: Option<Vector2<f64>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn read<R, I>(places: &[Place], files: I) -> Result<Vec<Sampled>, WeatherError>
where
    R: io::Read + io::Seek,
    I: IntoIterator<Item = R>,
{
    fn indexed<R>(message: &SubMessage<'_, R>, locations: &[(f64, f64)]) -> Result<SamplingGrid, Malformed>
    where R: Grib2Read {
        let section = message.section3()?;
        let sites = match &section.payload.template {
            GridDefinitionTemplate::_3_0(Template3_0 { lat_lon, .. }) => geographic(lat_lon, None, locations),
            GridDefinitionTemplate::_3_40(Template3_40 { gaussian, .. }) => geographic(gaussian, None, locations),
            GridDefinitionTemplate::_3_1(Template3_1 { lat_lon, rotation, .. }) => geographic(lat_lon, Some(rotated(&lat_lon.grid, rotation)?), locations),
            GridDefinitionTemplate::_3_41(Template3_41 { gaussian, rotation, .. }) => geographic(gaussian, Some(rotated(&gaussian.grid, rotation)?), locations),
            GridDefinitionTemplate::_3_10(Template3_10 { resolution_and_component_flags, .. })
            | GridDefinitionTemplate::_3_20(Template3_20 { resolution_and_component_flags, .. })
            | GridDefinitionTemplate::_3_30(Template3_30 { resolution_and_component_flags, .. }) =>
                projected(message.grid_shape()?, &section.payload.template, resolution_and_component_flags.0 & GRID_RELATIVE != 0, locations),
            _ => Err(Malformed::Grid),
        }?;
        let wanted = sites.iter().flat_map(|cell| cell.corners).collect::<HashSet<_>>();
        let (skips, corners): (Vec<_>, HashMap<_, _>) = message
            .ij()?
            .enumerate()
            .filter_map(|(index, (column, row))| wanted.contains(&(row, column)).then_some((index, (row, column))))
            .take(wanted.len())
            .enumerate()
            .scan(0, |next, (slot, (index, corner))| Some((index - mem::replace(next, index + 1), (corner, slot))))
            .unzip();
        let slot = |corner| corners.get(&corner).copied().ok_or(Malformed::Grid);
        let indexed_cells = |cell: Cell<(usize, usize)>| -> Result<_, Malformed> { Ok(Cell { corners: cell.corners.try_map(slot)?, ..cell }) };
        let sites = sites.into_iter().map(indexed_cells).collect::<Result<_, _>>()?;
        Ok(SamplingGrid { sites, skips })
    }

    fn sampled<R>(
        cache: &mut HashMap<GridDefinition, SamplingGrid>,
        values: &mut Vec<f64>,
        locations: &[(f64, f64)],
        message: SubMessage<'_, R>,
        mut receive: impl FnMut(usize, Option<u8>, Reading),
    ) -> Result<(), Malformed>
    where
        R: Grib2Read,
    {
        const METEOROLOGY: u8 = 0;
        const GEOPOTENTIAL: (u8, Option<u8>, Option<u8>) = (METEOROLOGY, Some(3), Some(4));
        const PARAMETERS: [(u8, u8, u8, Option<f64>, Field); 24] = {
            const GROUND: u8 = 1;
            const ATMOSPHERE: u8 = 10;
            const HEIGHT: u8 = 103;
            [
                (0, 0, HEIGHT, Some(2.0), Field::DryBulb),
                (0, 6, HEIGHT, Some(2.0), Field::DewPoint),
                (1, 1, HEIGHT, Some(2.0), Field::RelativeHumidity),
                (3, 0, GROUND, None, Field::Pressure),
                (3, 4, GROUND, None, Field::Orography),
                (3, 5, GROUND, None, Field::Orography),
                (5, 3, GROUND, None, Field::Infrared),
                (4, 7, GROUND, None, Field::GlobalIrradiance),
                (4, 13, GROUND, None, Field::DirectHorizontal),
                (2, 0, HEIGHT, Some(10.0), Field::WindDirection),
                (2, 1, HEIGHT, Some(10.0), Field::WindSpeed),
                (2, 2, HEIGHT, Some(10.0), Field::Eastward),
                (2, 3, HEIGHT, Some(10.0), Field::Northward),
                (6, 1, GROUND, None, Field::TotalSkyCover),
                (6, 1, ATMOSPHERE, None, Field::TotalSkyCover),
                (19, 0, GROUND, None, Field::Visibility),
                (1, 3, ATMOSPHERE, None, Field::PrecipitableWater),
                (1, 64, GROUND, None, Field::PrecipitableWater),
                (1, 64, ATMOSPHERE, None, Field::PrecipitableWater),
                (1, 11, GROUND, None, Field::SnowDepth),
                (19, 1, GROUND, None, Field::Albedo),
                (1, 7, GROUND, None, Field::PrecipitationRate),
                (1, 8, GROUND, None, Field::Precipitation),
                (1, 52, GROUND, None, Field::PrecipitationRate),
            ]
        };
        fn dated(time: &DateTime) -> Result<civil::DateTime, Malformed> {
            match (i16::try_from(time.year), i8::try_from(time.month), i8::try_from(time.day), i8::try_from(time.hour), i8::try_from(time.minute), i8::try_from(time.second)) {
                (Ok(year), Ok(month), Ok(day), Ok(hour), Ok(minute), Ok(seconds)) => Ok(civil::DateTime::new(year, month, day, hour, minute, seconds, 0)?),
                _ => Err(Malformed::Undated),
            }
        }
        let span = |time: &TimeRange<i32>| -> Result<Span, Malformed> {
            let length = i64::from(time.len);
            match Table4_4::try_from(time.unit.0).ok() {
                Some(Table4_4::Second) => Some(Span::new().try_seconds(length)),
                Some(Table4_4::Minute) => Some(Span::new().try_minutes(length)),
                Some(Table4_4::Hour) => Some(Span::new().try_hours(length)),
                Some(Table4_4::ThreeHours) => Some(Span::new().try_hours(length * 3)),
                Some(Table4_4::SixHours) => Some(Span::new().try_hours(length * 6)),
                Some(Table4_4::TwelveHours) => Some(Span::new().try_hours(length * 12)),
                Some(Table4_4::Day) => Some(Span::new().try_days(length)),
                Some(Table4_4::Month) => Some(Span::new().try_months(length)),
                Some(Table4_4::Year) => Some(Span::new().try_years(length)),
                Some(Table4_4::Decade) => Some(Span::new().try_years(length * 10)),
                Some(Table4_4::Normal) => Some(Span::new().try_years(length * 30)),
                Some(Table4_4::Century) => Some(Span::new().try_years(length * 100)),
                Some(_) | None => None,
            }
            .transpose()?
            .ok_or(Malformed::Undated)
        };
        let perturbation = |EnsembleForecast { perturbation_num, .. }: EnsembleForecast| Some(perturbation_num);
        let product = message.prod_def();
        let parameter = (message.indicator().discipline, product.parameter_category(), product.parameter_number());
        let surfaces = product.fixed_surfaces().filter(|_| matches!(product.prod_tmpl_num(), 0 | 1 | 8 | 11));
        let supported = PARAMETERS.into_iter().find_map(|(category, number, surface_type, height, field)| {
            (parameter == (METEOROLOGY, Some(category), Some(number))
                && surfaces.as_ref().is_some_and(|(surface, _)| surface.surface_type == surface_type && height.is_none_or(|metres| (surface.value() - metres).abs() < RESOLUTION)))
            .then_some(field)
        });
        let timing = supported.map(|_| message.section4()).transpose()?.and_then(|section| match section.payload.template {
            ProductDefinitionTemplate::_4_0(Template4_0 { forecast_time, .. }) => Some((forecast_time, None, None)),
            ProductDefinitionTemplate::_4_1(Template4_1 { forecast_time, emsemble_forecast, .. }) => Some((forecast_time, None, perturbation(emsemble_forecast))),
            ProductDefinitionTemplate::_4_8(Template4_8 { forecast_time, time_interval, .. }) => Some((forecast_time, Some(time_interval), None)),
            ProductDefinitionTemplate::_4_11(Template4_11 { forecast_time, emsemble_forecast, time_interval, .. }) => Some((forecast_time, Some(time_interval), perturbation(emsemble_forecast))),
            _ => None,
        });
        let resolved = supported
            .zip(timing)
            .map(|(field, (forecast_time, statistical, member))| -> Result<_, Malformed> {
                let origin = dated(&message.section1()?.payload.ref_time)?;
                let reference = Offset::UTC.to_timestamp(origin)?;
                let start = Offset::UTC.to_timestamp(origin.checked_add(span(&forecast_time.time)?)?)?;
                let over = match statistical {
                    None => Some((start, None)),
                    Some(Statistical { end_of_overall_time_interval, time_ranges, .. }) => {
                        let end = Offset::UTC.to_timestamp(dated(&end_of_overall_time_interval)?)?;
                        match &time_ranges {
                            [StatisticalProcess { statistical_process_type: process @ AVERAGE, .. }] if end > start => Some((end, Some(*process))),
                            [StatisticalProcess { statistical_process_type: process @ ACCUMULATION, .. }] if end > start && field != Field::Orography && field != Field::WindDirection =>
                                Some((end, Some(*process))),
                            _ => None,
                        }
                    }
                };
                Ok(over.map(|(end, process)| (member, Reading { field, reference, interval: Range { start, end }, process, value: None })))
            })
            .transpose()?
            .flatten();
        resolved.map_or_else(
            || Ok(()),
            |(member, reading)| {
                let definition = message.grid_def();
                let grid = match cache.get(definition) {
                    Some(grid) => grid,
                    None => cache.entry(definition.clone()).insert_entry(indexed(&message, locations)?).into_mut(),
                };
                let scale = match parameter {
                    GEOPOTENTIAL => Acceleration::new::<standard_gravity>(1.0).get::<meter_per_second_squared>().recip(),
                    _ => 1.0,
                };
                let decoder = Grib2SubmessageDecoder::from(message)?;
                let mut samples = decoder.dispatch()?;
                values.clear();
                grid.skips.iter().try_for_each(|&skip| samples.nth(skip).map(|value| values.push(f64::from(value))).ok_or(Malformed::Grid))?;
                grid.sites.iter().enumerate().for_each(|(site, cell)| {
                    let value = scale * cell.sample(values, reading.field);
                    receive(site, member, Reading { value: value.iter().all(|component| component.is_finite()).then_some(value), ..reading });
                });
                Ok(())
            },
        )
    }

    fn steps(mut readings: Vec<Reading>) -> Vec<(Range<Timestamp>, Vector2<f64>)> {
        readings.retain(|reading| reading.value.is_some());
        readings.sort_by_key(|reading| (reading.reference, reading.interval.start, reading.interval.end));
        let steps = readings
            .chunk_by(|earlier, later| earlier.reference == later.reference && earlier.interval.start == later.interval.start)
            .flat_map(|run| {
                let first = run[0];
                let before = Reading { interval: Range { start: first.interval.start, end: first.interval.start }, process: None, value: Some(Vector2::zeros()), ..first };
                iter::chain([before], run.iter().copied()).dedup_by(|earlier, later| earlier.interval.end == later.interval.end).array_windows::<2>()
            })
            .filter_map(|[before, after]| {
                let interval = Range { start: before.interval.end, end: after.interval.end };
                let elapsed = length(interval).as_secs_f64();
                let (previous, current) = before.value.zip(after.value)?;
                let prior = length(before.interval).as_secs_f64();
                let value = match (before.process, after.process) {
                    (None | Some(AVERAGE), Some(AVERAGE)) => current + (current - previous) * (prior / elapsed),
                    (Some(ACCUMULATION) | None, Some(ACCUMULATION)) => (current - previous) / elapsed,
                    (Some(AVERAGE), Some(ACCUMULATION)) => (current - previous * prior) / elapsed,
                    (Some(ACCUMULATION), Some(AVERAGE)) => (current * length(after.interval).as_secs_f64() - previous) / elapsed,
                    _ => current,
                };
                Some((interval, after.reference, value))
            })
            .collect_vec();
        let events = steps.iter().enumerate().flat_map(|(index, &(interval, ..))| [(interval.end, false, index), (interval.start, true, index)]).sorted_unstable().collect_vec();
        let priority = |index: usize| {
            let (interval, reference, _) = steps[index];
            (length(interval), Reverse(reference), index)
        };
        let mut active = BTreeSet::new();
        events
            .chunk_by(|earlier, later| earlier.0 == later.0)
            .array_windows()
            .filter_map(|[events, next]| {
                events.iter().for_each(|&(_, entering, index)| match entering.then_some(index) {
                    Some(index) => {
                        active.insert(priority(index));
                    }
                    None => {
                        active.remove(&priority(index));
                    }
                });
                active.first().map(|&(_, _, index)| (Range { start: events[0].0, end: next[0].0 }, steps[index].2))
            })
            .collect()
    }

    fn series(place: &Place, readings: Vec<Reading>) -> Result<Hours, WeatherError> {
        let (instants, periods): (Vec<_>, Vec<_>) = readings.into_iter().partition(|reading| reading.process.is_none());
        let ends = instants.iter().map(|reading| reading.interval.end).chain(periods.iter().flat_map(|reading| [reading.interval.start, reading.interval.end])).sorted_unstable().dedup().collect_vec();
        let lead = match *ends {
            [first, next, ..] if !periods.iter().any(|period| period.interval.start == first) => first.checked_sub(next.duration_since(first)).map(Some).map_err(WeatherError::from),
            [first] => Err(nev![Refusal::Instant(first)].into()),
            _ => Ok(None),
        }?;
        let steps = periods.into_iter().into_group_map_by(|reading| reading.field).into_iter().map(|(field, periods)| (field, steps(periods))).collect::<HashMap<_, _>>();
        let at = instants.into_iter().sorted_by_key(|reading| reading.reference).filter_map(|reading| Some(((reading.interval.end, reading.field), reading.value?))).collect::<HashMap<_, _>>();
        let hour = |interval: Range<Timestamp>| {
            let elapsed = length(interval);
            let mean = |field| {
                let steps = steps.get(&field)?;
                let &(step, sampled) = steps.get(steps.partition_point(|(step, _)| step.end <= interval.start))?;
                (step.start <= interval.start && step.end >= interval.end).then_some(sampled)
            };
            let reading = |field| mean(field).or_else(|| at.get(&(interval.end, field)).copied());
            let value = |field| reading(field).map(|sampled| sampled.x);
            let [dry_bulb, dew_point] = [Field::DryBulb, Field::DewPoint].map(|field| value(field).map(ThermodynamicTemperature::new::<kelvin>));
            let [infrared, global_irradiance, beam] =
                [Field::Infrared, Field::GlobalIrradiance, Field::DirectHorizontal].map(|field| value(field).map(|flux| HeatFluxDensity::new::<watt_per_square_meter>(flux.max(0.0))));
            let wind = reading(Field::Eastward).zip(reading(Field::Northward)).map(|(eastward, northward)| -(eastward + northward));
            let precipitation =
                mean(Field::Precipitation).map(|sampled| sampled.x).or_else(|| value(Field::PrecipitationRate)).map(|rate| Length::new::<millimeter>((rate * elapsed.as_secs_f64()).max(0.0)));
            Hour {
                interval,
                dry_bulb,
                dew_point,
                relative_humidity: value(Field::RelativeHumidity).map(|humidity| Ratio::new::<percent>(humidity).min(Ratio::new::<percent>(100.0))),
                pressure: value(Field::Pressure).map(Pressure::new::<pascal>),
                infrared,
                global_irradiance,
                diffuse_irradiance: global_irradiance.zip(beam).map(|(global, beam)| (global - beam).max(HeatFluxDensity::ZERO)),
                wind_direction: reading(Field::WindDirection).filter(|toward| toward.norm() > f64::EPSILON).or(wind.filter(|toward| toward.norm() > 0.0)).map(bearing),
                wind_speed: value(Field::WindSpeed).or_else(|| wind.as_ref().map(Vector2::norm)).map(Velocity::new::<meter_per_second>),
                total_sky_cover: value(Field::TotalSkyCover).map(Ratio::new::<percent>),
                visibility: value(Field::Visibility).map(Length::new::<meter>),
                precipitable_water: value(Field::PrecipitableWater).map(|depth| Length::new::<millimeter>(depth.max(0.0))),
                snow_depth: value(Field::SnowDepth).map(|depth| Length::new::<meter>(depth.max(0.0))),
                albedo: value(Field::Albedo).map(Ratio::new::<percent>),
                precipitation,
                precipitation_period: precipitation.map(|_| Time::new::<second>(elapsed.as_secs_f64())),
                ..
            }
        };
        let records = iter::chain(lead, ends.iter().copied()).array_windows::<2>().map(|[start, end]| hour(Range { start, end })).collect_vec();
        Hours::try_new(place.clone(), records)
    }

    let locations = &places.iter().map(|place| (place.position.latitude().get::<degree>(), place.position.longitude().get::<degree>())).collect_vec();
    let mut cache = HashMap::new();
    let mut values = Vec::new();
    let mut sites = vec![(None, BTreeMap::<_, Vec<Reading>>::new()); places.len()];
    let mut receive = |site: usize, member, reading: Reading| {
        let (surface, series) = &mut sites[site];
        match reading {
            Reading { field: Field::Orography, value, .. } => *surface = surface.or(value.map(|height| Length::new::<meter>(height.x))),
            reading @ Reading {
                field:
                    Field::DryBulb
                    | Field::DewPoint
                    | Field::RelativeHumidity
                    | Field::Pressure
                    | Field::Infrared
                    | Field::GlobalIrradiance
                    | Field::DirectHorizontal
                    | Field::WindDirection
                    | Field::WindSpeed
                    | Field::Eastward
                    | Field::Northward
                    | Field::TotalSkyCover
                    | Field::Visibility
                    | Field::PrecipitableWater
                    | Field::SnowDepth
                    | Field::Albedo
                    | Field::Precipitation
                    | Field::PrecipitationRate,
                ..
            } => series.entry(member).or_default().push(reading),
        }
    };
    let mut malformed = Vec::new();
    files.into_iter().enumerate().try_for_each(|(file, input)| -> Result<(), WeatherError> {
        let grid = grib::from_reader(input)?;
        grid.submessages().enumerate().for_each(|(message, (_, submessage))| {
            malformed.extend(sampled(&mut cache, &mut values, locations, submessage, &mut receive).err().map(|source| (Record::Message { file, message }, source)));
        });
        Ok(())
    })?;
    nonempty_collections::NEVec::try_from_vec(malformed).map_or(Ok(()), |records| Err(WeatherError::from(records)))?;
    iter::zip(places, sites)
        .map(|(place, (surface, readings))| {
            let members = readings.into_iter().map(|(member, readings)| series(place, readings).map(|hours| (member, hours))).collect::<Result<_, _>>()?;
            Ok(Sampled { surface, members })
        })
        .collect()
}
