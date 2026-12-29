use core::f64::consts::{PI, TAU};
use core::fmt::Write as _;
use core::num::NonZero;
use core::range::Range;
use core::{array, iter};
use std::io::Cursor;

use bounded_integer::BoundedU8;
use criterion::Throughput;
use itertools::{Itertools as _, iproduct, izip};
use jiff::tz::{Offset, TimeZone};
use jiff::{SignedDuration, ToSpan as _, civil};
use nalgebra::UnitQuaternion;
use ndarray::{Array1, s};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_site::solar::dome::patches;
use rasm_site::solar::{Refraction, Sun};
use rasm_site::{Elevation, Place, Position};
use rasm_weather::sky::{Matrix, Model, Sky, irradiance, matrix};
use rasm_weather::{Hour, Hours, epw, gridded};
use strum::VariantArray as _;
use uom::si::angle::{degree, radian};
use uom::si::f64::{Angle, HeatFluxDensity, Length, Ratio, ThermodynamicTemperature, Time, Velocity};
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::length::meter;
use uom::si::ratio::ratio;
use uom::si::solid_angle::steradian;
use uom::si::thermodynamic_temperature::{degree_celsius, kelvin};
use uom::si::time::second;
use uom::si::velocity::meter_per_second;

use super::solar::{Block, Exposure, place};

// --- [VALUES] --------------------------------------------------------------------------

const HOUR: SignedDuration = SignedDuration::from_hours(1);
const HOURS_PER_YEAR: u32 = 365 * 24;
const JANUARY_HOURS: u32 = 31 * 24;
const RECORDS: [u32; 2] = [JANUARY_HOURS, 10 * HOURS_PER_YEAR];

const WIND: f64 = 20.0;

const FORECAST: civil::Date = civil::date(2024, 1, 1);
const LATTICE: u8 = 64;
const LEADS: u16 = 24;

// --- [TYPES] ---------------------------------------------------------------------------

struct Dome {
    hours: Hours<Sun>,
    sky: Sky,
    weights: Array1<f64>,
}

struct Exposed {
    global: f64,
    block: Block,
    matrix: Matrix,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn summary(hours: &Hours) -> u64 {
    let records: &[Hour] = hours.as_ref();
    digest(records.iter().flat_map(|hour| [hour.interval.start.as_second().to_le_bytes(), (hour.dry_bulb.map_or(f64::NAN, |air| air.get::<kelvin>()) * 1.0e6).round().to_le_bytes()]))
}

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [HOURLY_SERIES]

fn climate() -> Hours<Sun> {
    let site = place();
    let latitude = site.position.latitude().get::<radian>().sin_cos();
    let year = must(Offset::UTC.to_timestamp(civil::date(2025, 1, 1).at(0, 0, 0, 0)));
    let flux = HeatFluxDensity::new::<watt_per_square_meter>;
    let records = (0..JANUARY_HOURS)
        .map(|index| {
            let [dry_bulb, beam, diffuse, global, _] = reading(latitude, index);
            let start = year + SignedDuration::from_hours(i64::from(index));
            Hour {
                interval: Range { start, end: start + HOUR },
                dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(dry_bulb)),
                global_irradiance: Some(flux(global)),
                direct_irradiance: Some(flux(beam)),
                diffuse_irradiance: Some(flux(diffuse)),
                ..
            }
        })
        .collect();
    must(must(Hours::try_new(site, records)).lit(Some(Refraction::Standard), Some(SignedDuration::from_secs(69))))
}

fn weather_file(records: u32) -> String {
    let latitude = place().position.latitude().get::<radian>().sin_cos();
    let first = civil::date(2001, 1, 1);
    let mut annual = String::new();
    first.series(1.day()).take_while(|date| date.year() == first.year()).cartesian_product(1..=24_u8).zip(0..records).for_each(|((date, hour), index)| {
        let [air, beam, diffuse, global, humidity] = reading(latitude, index);
        must(writeln!(
            annual,
            ",{month},{day},{hour},60,\"A7,B8\",{air},{dew},{humidity},84900,101,902,311,\
                 {global},{beam},{diffuse},32000,41000,23000,4567,270,3.7,8,5,12.5,1450,0,012345678,21,0.125,7,3,0.23,4.5,2",
            month = date.month(),
            day = date.day(),
            dew = air - 5.0,
        ));
    });
    let mut text = String::from(concat!(
        "LOCATION,Front Range,Colorado,USA,Synthetic annual climate,012345,40,3,0,100\n",
        "DESIGN CONDITIONS,0\n",
        "TYPICAL/EXTREME PERIODS,0\n",
        "GROUND TEMPERATURES,0\n",
        "HOLIDAYS/DAYLIGHT SAVINGS,No,0,0,0\n",
        "COMMENTS 1,Deterministic seasonal climate\n",
        "COMMENTS 2,Hourly observations with every field stated\n",
        "DATA PERIODS,1,1,Data,Tuesday,1/1,12/31"
    ));
    (first.year()..).cartesian_product(annual.lines()).take(must(usize::try_from(records))).for_each(|(year, row)| must(write!(text, "\n{year}{row}")));
    text
}

fn reading((sin, cos): (f64, f64), index: u32) -> [f64; 5] {
    let (day, hour) = (index / 24, index % 24 + 1);
    let season = (TAU * (f64::from(index) / f64::from(HOURS_PER_YEAR) - 0.55)).cos();
    let diurnal = (TAU * (f64::from(hour) / 24.0 - 0.625)).cos();
    let declination = (-23.44_f64).to_radians() * (TAU * (f64::from(day) + 10.0) / 365.0).cos();
    let height = sin.mul_add(declination.sin(), cos * declination.cos() * (TAU * (f64::from(hour) - 12.5) / 24.0).cos()).max(0.0);
    let lit = f64::from(height > 0.0);
    let (beam, diffuse) = (250.0_f64.mul_add(season, 550.0).round() * lit, 40.0_f64.mul_add(-season, 100.0).round() * lit);
    [4.0_f64.mul_add(diurnal, 11.0_f64.mul_add(season, 15.0)).round(), beam, diffuse, height.mul_add(beam, diffuse).round(), 20.0_f64.mul_add(-diurnal, 55.0).round()]
}

// --- [GRIB_MESSAGES]

fn affine_forecast() -> Vec<u8> {
    let section = |message: &mut Vec<u8>, number, parts: &[&[u8]]| {
        let length = size_of::<u32>() + size_of::<u8>() + parts.iter().map(|part| part.len()).sum::<usize>();
        message.extend(must(u32::try_from(length)).to_be_bytes());
        message.push(number);
        parts.iter().for_each(|part| message.extend_from_slice(part));
    };
    let side = u32::from(LATTICE);
    let points = side.pow(2).to_be_bytes();
    let bounds = ((side - 1) * 1_000_000).to_be_bytes();
    let step = 1_000_000_u32.to_be_bytes();
    let dimension = side.to_be_bytes();
    let date = [FORECAST.month().cast_unsigned(), FORECAST.day().cast_unsigned(), 0, 0, 0, 0, 1];
    let mut message = b"GRIB\0\0\0\x02".to_vec();
    let length = message.len()..message.len() + size_of::<u64>();
    message.extend([0; size_of::<u64>()]);
    section(&mut message, 1, &[&[0, 7, 0, 0, 35, 0, 1], &FORECAST.year().cast_unsigned().to_be_bytes(), &date]);
    section(&mut message, 3, &[&[0], &points, &[0; 4], &[6], &[255; 15], &dimension, &dimension, &[0; 4], &[255; 4], &[0; 8], &[0b0011_0000], &bounds, &bounds, &step, &step, &[0b0100_0000]]);

    let surface = [103, 0, 0, 0, 0, 2, 255, 255, 255, 255, 255, 255];
    section(&mut message, 4, &[&[0; 4], &[0, 0, 2, 0, 1, 0, 0, 0, 1], &0_u32.to_be_bytes(), &surface]);
    let lead_end = message.len() - surface.len();
    let lead = lead_end - size_of::<u32>()..lead_end;
    let packing = [0x80, 3, 0, 0, 8, 0];
    section(&mut message, 5, &[&points, &[0, 0], &[0; size_of::<f32>()], &packing]);
    let reference_end = message.len() - packing.len();
    let reference = reference_end - size_of::<f32>()..reference_end;
    section(&mut message, 6, &[&[255]]);
    let increments = iproduct!(0..LATTICE, 0..LATTICE).map(|(row, column)| row + 2 * column).collect_vec();
    section(&mut message, 7, &[&increments]);
    message.extend_from_slice(b"7777");
    let width = message.len();
    message[length].copy_from_slice(&must(u64::try_from(width)).to_be_bytes());
    let mut bytes = message.repeat(usize::from(LEADS));
    iter::zip(bytes.chunks_exact_mut(width), 1..=LEADS).for_each(|(forecast, hour)| {
        forecast[lead.clone()].copy_from_slice(&u32::from(hour).to_be_bytes());
        forecast[reference.clone()].copy_from_slice(&(270.0_f32 + f32::from(hour) / 8.0).to_be_bytes());
    });
    bytes
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!([Model::Perez, Model::Cie(BoundedU8::const_new::<12>())], [NonZero::<u8>::MIN, const { NonZero::new(11).unwrap() }]),
        |(model, subdivision)| {
            let regime = match model {
                Model::Perez => "perez",
                Model::Cie(_) => "cie",
            };
            let count = 144 * u64::from(subdivision.get()).pow(2) + 1;
            (Id::new("sky-matrix", regime, Size::new(count, "patches")), Throughput::Elements(count * u64::from(JANUARY_HOURS)))
        },
        |(model, subdivision)| Dome {
            hours: climate(),
            sky: Sky { model, subdivision, .. },
            weights: patches(subdivision, UnitQuaternion::identity()).skip(1).map(|patch| patch.direction.z * patch.solid_angle.get::<steradian>()).collect(),
        },
        |dome| matrix(&dome.hours, dome.sky, |_, hour| Some(hour.interval.start)),
        |dome, found| {
            let (groups, sky) = found.as_ref().or_refuse("sky matrix")?;
            let records: &[Hour] = dome.hours.as_ref();
            Refused::unless(groups.len() == records.len() && sky.radiance.dim() == (dome.weights.len() + 1, records.len()), "one ground and one patch row, one column per hour")?;
            let horizontal = sky.radiance.slice(s![1.., ..]).t().dot(&dome.weights);
            izip!(&horizontal, sky.radiance.row(0), records, groups)
                .map(|(&received, &ground, record, &(at, duration))| {
                    let span = record.interval.end.duration_since(record.interval.start).as_secs_f64();
                    Refused::unless(at == record.interval.start && duration == Time::new::<second>(span), "each column keeps its hour and duration")?;
                    let diffuse = record.diffuse_irradiance.or_refuse("diffuse irradiance of every hour")?.get::<watt_per_square_meter>();
                    Refused::near(received, diffuse, diffuse.max(1.0) * 1.0e-9, "diffuse horizontal per hour").map(|()| [received, ground])
                })
                .process_results(|columns| digest(columns.flatten().map(|value| (value * 1.0e6).round().to_le_bytes())))
        },
    )
    .chain(Case::new(
        iproduct!(Exposure::VARIANTS, [500_u32, 50_000]),
        |(&exposure, sensors)| Id::new("irradiance", exposure.into(), Size::new(u64::from(sensors), "sensors")),
        |(&exposure, sensors)| {
            let hours = climate();
            let records: &[Hour] = hours.as_ref();
            let diffuse = records.iter().filter_map(|record| record.diffuse_irradiance).map(|flux| flux.get::<watt_per_square_meter>()).sum::<f64>() / f64::from(JANUARY_HOURS);
            let sky = Sky { .. };
            let (_, matrix) = must(matrix(&hours, sky, |_, _| Some(0)));
            let slope = matrix
                .sun
                .iter()
                .map(|(_, toward, _)| toward.into_inner())
                .chain(patches(sky.subdivision, UnitQuaternion::identity()).map(|patch| patch.direction.into_inner()).filter(|toward| toward.z > 0.0))
                .map(|toward| toward.xy().norm() / toward.z)
                .fold(0.0, f64::max);
            Exposed { global: matrix.sun.iter().map(|&(_, toward, beam)| beam * toward.z).sum::<f64>() + diffuse, block: Block::new(exposure, sensors, slope), matrix }
        },
        |exposed| irradiance(&exposed.matrix, UnitQuaternion::identity(), &exposed.block.occlusion(), &exposed.block.sensors),
        |exposed, found| {
            let received = found.as_ref().or_refuse("irradiance")?.as_ref().left().or_refuse("solar spectrum in place of illuminance")?;
            Refused::unless(received.dim() == (exposed.block.sensors.len(), 1), "one row per sensor in the single exposure column")?;
            iter::zip(received.column(0), &exposed.block.sensors)
                .map(|(flux, sensor)| {
                    let value = flux.get::<watt_per_square_meter>();
                    Refused::near(value, Block::received(exposed.global, sensor), exposed.global * 1.0e-9, "open field equals global, none under the slab").map(|()| value)
                })
                .process_results(|values| digest(values.map(|value| (value * 1.0e6).round().to_le_bytes())))
        },
    ))
    .map(Case::pooled)
    .chain(Case::new(
        RECORDS,
        |records| Id::new("epw-read", "hourly", Size::new(u64::from(records), "records")),
        |records| (weather_file(records), must(usize::try_from(records))),
        |(text, _)| epw::read(text.as_bytes()),
        |(_, records), found| {
            let read = found.as_ref().or_refuse("EPW read")?;
            let hours: &[Hour] = read.hours.as_ref();
            Refused::equal(hours.len(), *records, "one hour per data row")?;
            let mut sink = Vec::new();
            epw::write(read, &mut sink).or_refuse("EPW write of the read file")?;
            Refused::unless(epw::read(sink.as_slice()).or_refuse("EPW read of the written file")? == *read, "write and read round trip")?;
            Ok(summary(&read.hours))
        },
    ))
    .chain(Case::new(
        RECORDS,
        |records| Id::new("epw-write", "hourly", Size::new(u64::from(records), "records")),
        |records| must(epw::read(weather_file(records).as_bytes())),
        |read| {
            let mut sink = Vec::new();
            epw::write(read, &mut sink).map(|()| sink)
        },
        |source, found| {
            let read = epw::read(found.as_ref().or_refuse("EPW write")?.as_slice()).or_refuse("EPW read of the written file")?;
            Refused::unless(read == *source, "read of write equals the source")?;
            Ok(summary(&read.hours))
        },
    ))
    .chain(Case::new(
        [1_u8, 100],
        |years| (Id::new("typical-year", "multi-year", Size::new(u64::from(years), "years")), Throughput::Elements(u64::from(years) * u64::from(HOURS_PER_YEAR))),
        |years| {
            let others = (1_u8..).flat_map(|step| [0.125 * f64::from(step), -0.125 * f64::from(step)]).take(usize::from(years - 1));
            let planted = WIND + others.clone().sum::<f64>() / f64::from((years - 1).max(1));
            let winds = iter::once(planted).chain(others.map(|offset| WIND + offset)).collect_vec();
            let profile: [_; 24] = array::from_fn(|hour| {
                let angle = f64::from(must(u8::try_from(hour)));
                let heating = (TAU * (angle - 15.0) / 24.0).cos();
                let solar = (700.0 * (PI * (angle - 6.0) / 12.0).sin()).max(0.0);
                (SignedDuration::from_hours(must(i64::try_from(hour))), heating, solar)
            });
            let first = civil::date(1991, 1, 1);
            let records = first
                .series(1.day())
                .take_while(|date| date.year() < first.year() + i16::from(years))
                .filter(|date| date.day_of_year_no_leap().is_some())
                .flat_map(|date| {
                    let index = date.year() - first.year();
                    let month = civil::date(first.year(), date.month(), 1);
                    let base = f64::from((i16::from(date.day()) - 1 + index).rem_euclid(i16::from(month.days_in_month())));
                    let season = (TAU * (f64::from(month.month()) - 7.0) / 12.0).cos();
                    let mean = 0.3_f64.mul_add(base, 10.0_f64.mul_add(season, 12.0));
                    let humidity = Ratio::new::<ratio>(0.01_f64.mul_add(base, 0.4));
                    let shade = 0.02_f64.mul_add(base, 1.0);
                    let wind = Velocity::new::<meter_per_second>(winds[usize::from(index.unsigned_abs())]);
                    let midnight = must(Offset::UTC.to_timestamp(date.at(0, 0, 0, 0)));
                    profile.iter().map(move |&(offset, heating, solar)| {
                        let start = midnight + offset;
                        Hour {
                            interval: Range { start, end: start + HOUR },
                            dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(4.0_f64.mul_add(heating, mean))),
                            relative_humidity: Some(humidity),
                            global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(solar * shade)),
                            wind_speed: Some(wind),
                            ..
                        }
                    })
                })
                .collect();
            (must(Hours::try_new(place(), records)), planted)
        },
        |(hours, _)| hours.typical(2023, const { NonZero::new(3).unwrap() }),
        |(_, planted), found| {
            let (typical, _) = found.as_ref().or_refuse("typical year")?;
            let records: &[Hour] = typical.as_ref();
            Refused::equal(records.len(), must(usize::try_from(HOURS_PER_YEAR)), "one hour per hour of a common year")?;
            records.iter().try_for_each(|record| {
                Refused::unless(record.wind_speed.or_refuse("wind speed of every hour")?.get::<meter_per_second>().total_cmp(planted).is_eq(), "every month from the planted year")
            })?;
            Ok(summary(typical))
        },
    ))
    .chain(Case::new(
        [100_u32, 10_000],
        |sites| (Id::new("grib-sample", "affine", Size::new(u64::from(sites), "sites")), Throughput::Elements(u64::from(sites) * u64::from(LEADS))),
        |sites| {
            let span = u32::from(LATTICE - 1);
            let cells = span.pow(2);
            let places = (0..sites)
                .map(|index| {
                    let cell = index * 13 % cells;
                    let (row, column) = (f64::from(index / cells % 7 + 1) / 8.0, f64::from(index % 7 + 1) / 8.0);
                    Place {
                        position: must(Position::try_new(Angle::new::<degree>(f64::from(cell / span) + row), Angle::new::<degree>(f64::from(cell % span) + column))),
                        elevation: must(Elevation::try_new(Length::new::<meter>(0.0))),
                        zone: TimeZone::UTC,
                    }
                })
                .collect_vec();
            (places, affine_forecast())
        },
        |(places, bytes)| gridded::Sampler::new(places, Length::new::<meter>(2.0), Length::new::<meter>(10.0)).read([Cursor::new(bytes.as_slice())]),
        |(places, _), found| {
            let found = found.as_ref().or_refuse("GRIB sampling")?;
            Refused::equal(found.len(), places.len(), "one sample per site")?;
            let forecast = must(Offset::UTC.to_timestamp(FORECAST.at(0, 0, 0, 0)));
            iter::zip(found, places)
                .map(|(sample, place)| {
                    let series = sample.members.get(&None).or_refuse("deterministic member")?;
                    let (sampled, hours): (&Place, &[Hour]) = (series.as_ref(), series.as_ref());
                    Refused::unless(sample.members.len() == 1 && sample.surface.is_none() && sampled == place && hours.len() == usize::from(LEADS), "site identity and one hour per forecast lead")?;
                    Ok::<_, Refused>(izip!(iter::repeat(place), hours, 1..=LEADS))
                })
                .flatten_ok()
                .map(|reading| {
                    let (place, hour, lead) = reading?;
                    let end = forecast + SignedDuration::from_hours(i64::from(lead));
                    let expected = 270.0 + 2.0_f64.mul_add(place.position.longitude().get::<degree>(), f64::from(lead) + place.position.latitude().get::<degree>()) / 8.0;
                    let temperature = hour.dry_bulb.or_refuse("interpolated temperature")?.get::<kelvin>();
                    Refused::unless(hour.interval.end == end && hour.interval.start == end - HOUR, "forecast valid times")?;
                    Refused::near(temperature, expected, 1.0e-8, "affine field reproduced").and(Ok(temperature))
                })
                .process_results(|temperatures| digest(temperatures.map(|temperature| (temperature * 1.0e6).round().to_le_bytes())))
        },
    ))
}
