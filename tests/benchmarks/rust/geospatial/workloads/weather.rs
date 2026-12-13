use core::f64::consts::{PI, TAU};
use core::iter;
use core::num::NonZero;
use core::range::Range;
use std::io::Cursor;

use bounded_integer::BoundedU8;
use itertools::{Either, Itertools as _, iproduct};
use jiff::civil::{self, Date};
use jiff::tz::TimeZone;
use jiff::{SignedDuration, Timestamp, ToSpan as _};
use nalgebra::UnitQuaternion;
use ndarray::Array2;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_site::{Elevation, Place, Position};
use rasm_solar_geometry::{Refraction, Sun, patches};
use rasm_weather::epw::{self, Epw, Period};
use rasm_weather::gridded::{self, Sampled};
use rasm_weather::{Hour, Hours, Matrix, Model, Sky, WeatherError, irradiance, matrix};
use strum::VariantArray as _;
use uom::si::angle::{degree, radian};
use uom::si::f64::{Angle, HeatFluxDensity, Illuminance, Length, Ratio, ThermodynamicTemperature, Time, Velocity};
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::length::meter;
use uom::si::ratio::ratio;
use uom::si::solid_angle::steradian;
use uom::si::thermodynamic_temperature::{degree_celsius, kelvin};
use uom::si::velocity::meter_per_second;

use super::solar_geometry::{Block, Exposure, place};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Distribution {
    Perez,
    Cie,
}

impl Distribution {
    const fn model(self) -> Model {
        match self {
            Self::Perez => Model::Perez,
            Self::Cie => Model::Cie(BoundedU8::const_new::<12>()),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBDIVISIONS: [NonZero<u8>; 2] = [NonZero::<u8>::MIN, NonZero::new(11).unwrap()];
const SENSORS: [u32; 2] = [500, 50_000];
const RECORDS: [u32; 2] = [744, 87_600];
const ARCHIVED_YEARS: [u8; 2] = [1, 100];
const SITES: [u32; 2] = [100, 10_000];
const HOURS_PER_YEAR: u32 = 8_760;
const COMMON_YEAR: usize = 8_760;
const MONTH_DAYS: [u8; 12] = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
const EXPOSED_DAYS: u32 = 31;
const YEAR: Timestamp = Timestamp::constant(1_735_689_600, 0);
const FORECAST: Timestamp = Timestamp::constant(1_704_067_200, 0);
const DELTA_T: SignedDuration = SignedDuration::from_secs(69);
const FIRST_RECORDED: u32 = 2001;
const FIRST_ARCHIVED: i16 = 1991;
const TYPICAL_YEAR: i16 = 2023;
const WIND: f64 = 20.0;
const WIND_STEP: f64 = 0.125;
const LEADS: u16 = 24;
const LATTICE: u8 = 64;
const HEADER: &str = concat!(
    "LOCATION,Front Range,Colorado,USA,Synthetic annual climate,012345,40,3,0,100\n",
    "DESIGN CONDITIONS,0\n",
    "TYPICAL/EXTREME PERIODS,0\n",
    "GROUND TEMPERATURES,0\n",
    "HOLIDAYS/DAYLIGHT SAVINGS,No,0,0,0\n",
    "COMMENTS 1,Deterministic seasonal climate\n",
    "COMMENTS 2,Hourly observations with every field stated\n",
    "DATA PERIODS,1,1,Data,Tuesday,1/1,12/31"
);

// --- [MODELS] --------------------------------------------------------------------------

struct Dome {
    hours: Hours<Sun>,
    sky: Sky,
    weights: Vec<f64>,
}

impl Dome {
    fn new(distribution: Distribution, subdivision: NonZero<u8>) -> Self {
        Self {
            hours: climate(EXPOSED_DAYS),
            sky: Sky { model: distribution.model(), subdivision, .. },
            weights: patches(subdivision, UnitQuaternion::identity()).skip(1).map(|patch| patch.direction.z * patch.solid_angle.get::<steradian>()).collect(),
        }
    }

    fn matrix(&self) -> Result<(Vec<(Timestamp, Time)>, Matrix), WeatherError> { matrix(&self.hours, self.sky, |_, hour| Some(hour.interval.start)) }

    fn check(&self, found: &Result<(Vec<(Timestamp, Time)>, Matrix), WeatherError>) -> Result<u64, Refused> {
        let (groups, sky) = found.as_ref().or_refuse("sky matrix")?;
        let records: &[Hour] = self.hours.as_ref();
        Refused::unless(groups.len() == records.len() && sky.radiance.dim() == (self.weights.len() + 1, records.len()), "one ground and one patch row, one column per hour")?;
        let horizontal = sky.radiance.columns().into_iter().map(|column| iter::zip(column.iter().skip(1), &self.weights).map(|(radiance, weight)| radiance * weight).sum::<f64>()).collect_vec();
        iter::zip(&horizontal, records).try_for_each(|(&received, record)| {
            let diffuse = record.diffuse_irradiance.or_refuse("diffuse irradiance of every hour")?.get::<watt_per_square_meter>();
            Refused::near(received, diffuse, diffuse.max(1.0) * 1.0e-9, "diffuse horizontal per hour")
        })?;
        Ok(digest(iter::zip(horizontal, sky.radiance.row(0)).flat_map(|(received, &ground)| [received, ground]).map(|value| (value * 1.0e6).round().to_le_bytes())))
    }
}

struct Exposed {
    global: f64,
    block: Block,
    matrix: Matrix,
}

impl Exposed {
    fn new(exposure: Exposure, sensors: u32) -> Self {
        let hours = climate(EXPOSED_DAYS);
        let records: &[Hour] = hours.as_ref();
        let diffuse = records.iter().filter_map(|record| record.diffuse_irradiance).map(|flux| flux.get::<watt_per_square_meter>()).sum::<f64>() / f64::from(EXPOSED_DAYS * 24);
        let (_, matrix) = must(matrix(&hours, Sky { .. }, |_, _| Some(0)));
        let slope = matrix
            .sun
            .iter()
            .map(|(_, toward, _)| toward.into_inner())
            .chain(patches(NonZero::<u8>::MIN, UnitQuaternion::identity()).map(|patch| patch.direction.into_inner()).filter(|toward| toward.z > 0.0))
            .map(|toward| toward.xy().norm() / toward.z)
            .fold(0.0, f64::max);
        Self { global: matrix.sun.iter().map(|&(_, toward, beam)| beam * toward.z).sum::<f64>() + diffuse, block: Block::new(exposure, sensors, slope), matrix }
    }

    fn irradiance(&self) -> Result<Either<Array2<HeatFluxDensity>, Array2<Illuminance>>, WeatherError> {
        irradiance(&self.matrix, UnitQuaternion::identity(), &self.block.occlusion(), &self.block.sensors)
    }

    fn check(&self, found: &Result<Either<Array2<HeatFluxDensity>, Array2<Illuminance>>, WeatherError>) -> Result<u64, Refused> {
        let received = found.as_ref().or_refuse("irradiance")?.as_ref().left().or_refuse("solar spectrum in place of illuminance")?;
        Refused::unless(received.dim() == (self.block.sensors.len(), 1), "one row per sensor in the single annual column")?;
        iter::zip(received.column(0), &self.block.sensors).try_for_each(|(flux, sensor)| {
            Refused::near(flux.get::<watt_per_square_meter>(), if Block::shaded(sensor) { 0.0 } else { self.global }, self.global * 1.0e-9, "open field equals global, none under the slab")
        })?;
        Ok(digest(received.iter().map(|flux| (flux.get::<watt_per_square_meter>() * 1.0e6).round().to_le_bytes())))
    }
}

struct Recorded {
    text: String,
    records: usize,
}

impl Recorded {
    fn new(records: u32) -> Self { Self { text: weather_file(records), records: must(usize::try_from(records)) } }

    fn read(&self) -> Result<Epw, WeatherError> { epw::read(self.text.as_bytes()) }

    fn check(&self, found: &Result<Epw, WeatherError>) -> Result<u64, Refused> {
        let read = found.as_ref().or_refuse("EPW read")?;
        let hours: &[Hour] = read.hours.as_ref();
        Refused::equal(hours.len(), self.records, "one hour per data row")?;
        let mut sink = Vec::new();
        epw::write(read, &mut sink).or_refuse("EPW write of the read file")?;
        Refused::unless(epw::read(sink.as_slice()).or_refuse("EPW read of the written file")? == *read, "write and read round trip")?;
        Ok(summary(read))
    }
}

struct Archive {
    hours: Hours,
    planted: f64,
}

impl Archive {
    fn new(years: u8) -> Self {
        let others = (1..years)
            .map(|index| {
                WIND_STEP
                    * match index % 2 {
                        0 => -f64::from(index / 2),
                        _ => f64::from(index / 2 + 1),
                    }
            })
            .collect_vec();
        let planted = WIND + others.iter().sum::<f64>() / f64::from((years - 1).max(1));
        let records = iter::once(planted)
            .chain(others.iter().map(|offset| WIND + offset))
            .zip(0_u8..)
            .flat_map(|(wind, index)| {
                let year = FIRST_ARCHIVED + i16::from(index);
                civil::date(year, 1, 1)
                    .series(1.day())
                    .take_while(move |date| date.year() == year)
                    .filter(|date| (date.month(), date.day()) != (2, 29))
                    .flat_map(move |date| (0..24_i8).map(move |hour| archived(date, hour, index, wind)))
            })
            .collect();
        Self { hours: must(Hours::try_new(place(), records)), planted }
    }

    fn check(&self, found: &Result<(Hours, Vec<Period>), WeatherError>) -> Result<u64, Refused> {
        let (typical, _) = found.as_ref().or_refuse("typical year")?;
        let records: &[Hour] = typical.as_ref();
        Refused::equal(records.len(), COMMON_YEAR, "one hour per hour of a common year")?;
        records.iter().try_for_each(|record| {
            Refused::unless(record.wind_speed.or_refuse("wind speed of every hour")?.get::<meter_per_second>().total_cmp(&self.planted).is_eq(), "every month from the planted year")
        })?;
        Ok(digest(records.iter().flat_map(|record| [record.interval.start.as_second().to_le_bytes(), (record.dry_bulb.map_or(f64::NAN, |air| air.get::<kelvin>()) * 1.0e6).round().to_le_bytes()])))
    }
}

struct Gridded {
    places: Vec<Place>,
    bytes: Vec<u8>,
}

impl Gridded {
    fn new(sites: u32) -> Self {
        let (side, span) = (u32::from(LATTICE), u32::from(LATTICE - 1));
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
            .collect();
        let section = |number: u8, payload: Vec<u8>| [must(u32::try_from(payload.len() + 5)).to_be_bytes().to_vec(), vec![number], payload].concat();
        let increments = (0..LATTICE).flat_map(|row| (0..LATTICE).map(move |column| row + 2 * column)).collect_vec();
        let grid = [
            vec![0],
            side.pow(2).to_be_bytes().to_vec(),
            vec![0, 0],
            0_u16.to_be_bytes().to_vec(),
            vec![6],
            vec![255; 15],
            side.to_be_bytes().repeat(2),
            0_u32.to_be_bytes().to_vec(),
            u32::MAX.to_be_bytes().to_vec(),
            0_u32.to_be_bytes().repeat(2),
            vec![0b0011_0000],
            ((side - 1) * 1_000_000).to_be_bytes().repeat(2),
            1_000_000_u32.to_be_bytes().repeat(2),
            vec![0b0100_0000],
        ]
        .concat();
        let bytes = (1..=LEADS)
            .flat_map(|lead| {
                let payload = [
                    section(1, [vec![0, 7, 0, 0, 35, 0, 1], 2024_u16.to_be_bytes().to_vec(), vec![1, 1, 0, 0, 0], vec![0, 1]].concat()),
                    section(3, grid.clone()),
                    section(
                        4,
                        [vec![0, 0], 0_u16.to_be_bytes().to_vec(), vec![0, 0, 2, 0, 1, 0, 0, 0, 1], u32::from(lead).to_be_bytes().to_vec(), vec![103, 0], 2_u32.to_be_bytes().to_vec(), vec![255; 6]]
                            .concat(),
                    ),
                    section(5, [side.pow(2).to_be_bytes().to_vec(), vec![0, 0], (270.0_f32 + f32::from(lead) / 8.0).to_be_bytes().to_vec(), vec![0x80, 3, 0, 0, 8, 0]].concat()),
                    section(6, vec![255]),
                    section(7, increments.clone()),
                    b"7777".to_vec(),
                ]
                .concat();
                [b"GRIB\0\0\0\x02".to_vec(), must(u64::try_from(payload.len() + 16)).to_be_bytes().to_vec(), payload].concat()
            })
            .collect();
        Self { places, bytes }
    }

    fn read(&self) -> Result<Vec<Sampled>, WeatherError> { gridded::read(&self.places, [Cursor::new(self.bytes.as_slice())]) }

    fn check(&self, found: &Result<Vec<Sampled>, WeatherError>) -> Result<u64, Refused> {
        let found = found.as_ref().or_refuse("GRIB sampling")?;
        Refused::equal(found.len(), self.places.len(), "one sample per site")?;
        let temperatures = iter::zip(found, &self.places)
            .map(|(sample, place)| {
                let series = sample.members.get(&None).or_refuse("deterministic member")?;
                let (sampled, hours): (&Place, &[Hour]) = (series.as_ref(), series.as_ref());
                Refused::unless(sample.members.len() == 1 && sample.surface.is_none() && sampled == place && hours.len() == usize::from(LEADS), "site identity and one hour per forecast lead")?;
                iter::zip(hours, 1..=LEADS)
                    .map(|(hour, lead)| {
                        let end = FORECAST + SignedDuration::from_hours(i64::from(lead));
                        let expected = 270.0 + 2.0_f64.mul_add(place.position.longitude().get::<degree>(), f64::from(lead) + place.position.latitude().get::<degree>()) / 8.0;
                        let temperature = hour.dry_bulb.or_refuse("interpolated temperature")?.get::<kelvin>();
                        Refused::unless(hour.interval.end == end && hour.interval.start == end - SignedDuration::from_hours(1), "forecast valid times")?;
                        Refused::near(temperature, expected, 1.0e-8, "affine field reproduced").map(|()| temperature)
                    })
                    .process_results(|temperatures| temperatures.collect_vec())
            })
            .process_results(|sites| sites.collect_vec())?;
        Ok(digest(temperatures.into_iter().flatten().map(|temperature| (temperature * 1.0e6).round().to_le_bytes())))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let matrices = iproduct!(Distribution::VARIANTS, SUBDIVISIONS).map(|(&distribution, subdivision)| {
        let patches = 144 * u64::from(subdivision.get()).pow(2) + 1;
        Case::new(
            Id::new("sky-matrix", distribution.into(), Size::new(patches, "patches")),
            Throughput::Elements(patches * u64::from(EXPOSED_DAYS * 24)),
            move || Dome::new(distribution, subdivision),
            Dome::matrix,
            Dome::check,
        )
        .pooled()
    });
    let exposures = iproduct!(Exposure::VARIANTS, SENSORS).map(|(&exposure, sensors)| {
        Case::new(
            Id::new("irradiance", exposure.into(), Size::new(u64::from(sensors), "sensors")),
            Throughput::Elements(u64::from(sensors)),
            move || Exposed::new(exposure, sensors),
            Exposed::irradiance,
            Exposed::check,
        )
        .pooled()
    });
    let reads = RECORDS.into_iter().map(|records| {
        Case::new(Id::new("epw-read", "hourly", Size::new(u64::from(records), "records")), Throughput::Elements(u64::from(records)), move || Recorded::new(records), Recorded::read, Recorded::check)
    });
    let writes = RECORDS.into_iter().map(|records| {
        Case::new(
            Id::new("epw-write", "hourly", Size::new(u64::from(records), "records")),
            Throughput::Elements(u64::from(records)),
            move || must(epw::read(weather_file(records).as_bytes())),
            |read| {
                let mut sink = Vec::new();
                epw::write(read, &mut sink).map(|()| sink)
            },
            written,
        )
    });
    let typical = ARCHIVED_YEARS.into_iter().map(|years| {
        Case::new(
            Id::new("typical-year", "multi-year", Size::new(u64::from(years), "years")),
            Throughput::Elements(u64::from(years) * u64::from(HOURS_PER_YEAR)),
            move || Archive::new(years),
            |archive| archive.hours.typical(TYPICAL_YEAR),
            Archive::check,
        )
    });
    let grids = SITES.into_iter().map(|sites| {
        Case::new(
            Id::new("grib-sample", "affine", Size::new(u64::from(sites), "sites")),
            Throughput::Elements(u64::from(sites) * u64::from(LEADS)),
            move || Gridded::new(sites),
            Gridded::read,
            Gridded::check,
        )
        .concurrent()
    });
    matrices.chain(exposures).chain(reads).chain(writes).chain(typical).chain(grids)
}

fn reading(latitude: Angle, index: u32) -> [f64; 5] {
    let (day, hour) = (index / 24, index % 24 + 1);
    let season = (TAU * (f64::from(index) / f64::from(HOURS_PER_YEAR) - 0.55)).cos();
    let diurnal = (TAU * (f64::from(hour) / 24.0 - 0.625)).cos();
    let declination = (-23.44_f64).to_radians() * (TAU * (f64::from(day) + 10.0) / 365.0).cos();
    let (sin, cos) = latitude.get::<radian>().sin_cos();
    let height = sin.mul_add(declination.sin(), cos * declination.cos() * (TAU * (f64::from(hour) - 12.5) / 24.0).cos()).max(0.0);
    let lit = f64::from(height > 0.0);
    let (beam, diffuse) = (250.0_f64.mul_add(season, 550.0).round() * lit, 40.0_f64.mul_add(-season, 100.0).round() * lit);
    [4.0_f64.mul_add(diurnal, 11.0_f64.mul_add(season, 15.0)).round(), beam, diffuse, height.mul_add(beam, diffuse).round(), 20.0_f64.mul_add(-diurnal, 55.0).round()]
}

fn climate(days: u32) -> Hours<Sun> {
    let site = place();
    let flux = HeatFluxDensity::new::<watt_per_square_meter>;
    let records = (0..days * 24)
        .map(|index| {
            let [dry_bulb, beam, diffuse, global, _] = reading(site.position.latitude(), index);
            let start = YEAR + SignedDuration::from_hours(i64::from(index));
            Hour {
                interval: Range { start, end: start + SignedDuration::from_hours(1) },
                dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(dry_bulb)),
                global_irradiance: Some(flux(global)),
                direct_irradiance: Some(flux(beam)),
                diffuse_irradiance: Some(flux(diffuse)),
                ..
            }
        })
        .collect();
    must(must(Hours::try_new(site, records)).lit(Some(Refraction::Standard), Some(DELTA_T)))
}

fn weather_file(records: u32) -> String {
    let latitude = place().position.latitude();
    let rows = (FIRST_RECORDED..).flat_map(|year| {
        iter::zip(MONTH_DAYS, 1_u8..)
            .flat_map(|(days, month)| (1..=days).flat_map(move |day| (1..=24_u8).map(move |hour| (month, day, hour))))
            .zip(0_u32..)
            .map(move |((month, day, hour), index)| {
                let [air, beam, diffuse, global, humidity] = reading(latitude, index);
                format!(
                    "{year},{month},{day},{hour},60,\"A7,B8\",{air},{dew},{humidity},84900,101,902,311,{global},{beam},{diffuse},32000,41000,23000,4567,270,3.7,8,5,12.5,1450,0,012345678,21,0.125,7,3,0.23,4.5,2",
                    dew = air - 5.0
                )
            })
    });
    iter::once(HEADER.to_owned()).chain(rows.take(must(usize::try_from(records)))).join("\n")
}

fn archived(date: Date, hour: i8, index: u8, wind: f64) -> Hour {
    let base = (i16::from(date.day()) - 1 + i16::from(index)).rem_euclid(i16::from(MONTH_DAYS[usize::from(date.month().unsigned_abs()) - 1]));
    let start = must(TimeZone::UTC.to_timestamp(date.at(hour, 0, 0, 0)));
    let (month, hour) = (f64::from(date.month()), f64::from(hour));
    Hour {
        interval: Range { start, end: start + SignedDuration::from_hours(1) },
        dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(
            4.0_f64.mul_add((TAU * (hour - 15.0) / 24.0).cos(), 0.3_f64.mul_add(f64::from(base), 10.0_f64.mul_add((TAU * (month - 7.0) / 12.0).cos(), 12.0))),
        )),
        relative_humidity: Some(Ratio::new::<ratio>(0.01_f64.mul_add(f64::from(base), 0.4))),
        global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>((700.0 * (PI * (hour - 6.0) / 12.0).sin()).max(0.0) * 0.02_f64.mul_add(f64::from(base), 1.0))),
        wind_speed: Some(Velocity::new::<meter_per_second>(wind)),
        ..
    }
}

fn summary(read: &Epw) -> u64 {
    let hours: &[Hour] = read.hours.as_ref();
    digest(hours.iter().flat_map(|hour| [hour.interval.start.as_second().to_le_bytes(), (hour.dry_bulb.map_or(f64::NAN, |air| air.get::<kelvin>()) * 1.0e6).round().to_le_bytes()]))
}

fn written(source: &Epw, found: &Result<Vec<u8>, WeatherError>) -> Result<u64, Refused> {
    let read = epw::read(found.as_ref().or_refuse("EPW write")?.as_slice()).or_refuse("EPW read of the written file")?;
    Refused::unless(read == *source, "read of write equals the source")?;
    Ok(summary(&read))
}
