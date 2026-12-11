use core::f64::consts::TAU;
use core::hash::{Hash as _, Hasher as _};
use core::iter;
use std::io::Cursor;

use itertools::Either;
use jiff::tz::TimeZone;
use jiff::{SignedDuration, Timestamp};
use rasm_bench::assert_digest;
use rasm_site::{Elevation, Place, Position};
use rasm_weather::epw::{self, Epw};
use rasm_weather::gridded::{self, Sampled};
use rasm_weather::{Ceiling, Conditions, Hour, pmv, utci};
use thermalcomfort::models::pmv::PmvPpdIsoOptions;
use thermalcomfort::models::utci::StressCategory;
use thermalcomfort::{ClothingInsulation, MetabolicRate, PmvPpdResult};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length, Ratio, ThermodynamicTemperature, Velocity};
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::illuminance::lux;
use uom::si::length::{centimeter, kilometer, meter, millimeter};
use uom::si::luminance::candela_per_square_meter;
use uom::si::pressure::pascal;
use uom::si::ratio::{percent, ratio};
use uom::si::thermodynamic_temperature::{degree_celsius, kelvin};
use uom::si::time::{day as time_day, hour as time_hour};
use uom::si::velocity::meter_per_second;
use xxhash_rust::xxh3::Xxh3;

use super::{Failure, Oracle, Regime};

// --- [CONSTANTS] ------------------------------------------------------------------------

pub(crate) const ANNUAL_HOURS: usize = 365 * 24;

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct EpwYear {
    bytes: String,
    expected: Vec<[f64; 5]>,
    regime: Regime,
}

impl EpwYear {
    pub(crate) fn new(regime: Regime) -> Self {
        const MONTH_DAYS: [u8; 12] = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
        let header = concat!(
            "LOCATION,Front Range,Colorado,USA,Synthetic annual climate,012345,40,-105,-7,1600\n",
            "DESIGN CONDITIONS,0\n",
            "TYPICAL/EXTREME PERIODS,0\n",
            "GROUND TEMPERATURES,0\n",
            "HOLIDAYS/DAYLIGHT SAVINGS,No,0,0,0\n",
            "COMMENTS 1,Deterministic seasonal climate\n",
            "COMMENTS 2,Hourly observations with EnergyPlus missing codes\n",
            "DATA PERIODS,1,1,Data,Tuesday,1/1,12/31"
        );
        let (rows, expected): (Vec<_>, Vec<_>) = MONTH_DAYS
            .into_iter()
            .enumerate()
            .flat_map(|(month, days)| (1..=days).flat_map(move |day| (1..=24_u8).map(move |hour| (month + 1, day, hour))))
            .zip(0..)
            .map(|((month, day, hour), index)| {
                let season = (TAU * (f64::from(index) / 8760.0 - 0.55)).cos();
                let diurnal = (TAU * (f64::from(hour) / 24.0 - 0.625)).cos();
                let (air, rh, beam, diffuse) = match regime {
                    Regime::Easy => (18.0, 50.0, 450.0, 90.0),
                    Regime::Hard => (
                        4.0_f64.mul_add(diurnal, 11.0_f64.mul_add(season, 15.0)).round(),
                        20.0_f64.mul_add(-diurnal, 55.0).round(),
                        250.0_f64.mul_add(season, 550.0).round(),
                        40.0_f64.mul_add(-season, 100.0).round(),
                    ),
                };
                let latitude = 40.0_f64.to_radians();
                let declination = (-23.44_f64).to_radians() * (TAU * (f64::from(index / 24) + 10.0) / 365.0).cos();
                let hour_angle = TAU * (f64::from(hour) - 12.5) / 24.0;
                let sun_height = latitude.sin().mul_add(declination.sin(), latitude.cos() * declination.cos() * hour_angle.cos()).max(0.0);
                let (beam, diffuse) = if sun_height > 0.0 { (beam, diffuse) } else { (0.0, 0.0) };
                let global = sun_height.mul_add(beam, diffuse).round();
                let (measurements, remaining) = match regime {
                    Regime::Easy =>
                        (format!(",{air},99.9,{rh},999999,9999,9999,9999,{global},{beam},{diffuse}"), "999900,999900,999900,9999,999,999,99,99,9999,99999,9,999999999,999,0.999,999,99,999,999,99"),
                    Regime::Hard => (
                        format!("\"A7,B8\",{air},{dew},{rh},84900,101,902,311,{global},{beam},{diffuse}", dew = air - 5.0),
                        "32000,41000,23000,4567,270,3.7,8,5,12.5,1450,0,012345678,21,0.125,7,3,0.23,4.5,2",
                    ),
                };
                (format!("2019,{month},{day},{hour},60,{measurements},{remaining}"), [air, rh, beam, diffuse, global])
            })
            .unzip();
        Self { bytes: [header, &rows.join("\n")].join("\n"), expected, regime }
    }

    pub(crate) fn evaluate(&self) -> Result<Epw, Failure> { Ok(epw::read(self.bytes.as_bytes())?) }

    pub(crate) fn verify(&self, epw: &Epw) -> Result<u64, Failure> {
        let hours: &[Hour] = epw.hours.as_ref();
        let start: Timestamp = "2019-01-01T07:00:00Z".parse()?;
        let place: &Place = epw.hours.as_ref();
        (hours.len() == ANNUAL_HOURS
            && epw.station.wmo == "012345"
            && place.zone.to_fixed_offset()?.seconds() == -7 * 3600
            && (place.position.latitude().get::<degree>() - 40.0).abs() < 1.0e-10
            && (place.position.longitude().get::<degree>() + 105.0).abs() < 1.0e-10
            && (place.elevation.get::<meter>() - 1600.0).abs() < 1.0e-10
            && epw.years.is_none())
        .then_some(())
        .ok_or(Failure::Oracle(Oracle::EpwLocation))?;
        let mut hasher = Xxh3::new();
        let mut oracle = Xxh3::new();
        for ((record, expected), index) in iter::zip(hours, &self.expected).zip(0_i64..) {
            let expected_start = start.checked_add(SignedDuration::from_hours(index))?;
            (record.interval.start == expected_start && record.interval.end == expected_start.checked_add(SignedDuration::from_hours(1))?)
                .then_some(())
                .ok_or(Failure::Oracle(Oracle::EpwTimestamps))?;
            let readings = [
                record.dry_bulb.map(|value| value.get::<degree_celsius>()),
                record.relative_humidity.map(|value| value.get::<percent>()),
                record.direct_irradiance.map(|value| value.get::<watt_per_square_meter>()),
                record.diffuse_irradiance.map(|value| value.get::<watt_per_square_meter>()),
                record.global_irradiance.map(|value| value.get::<watt_per_square_meter>()),
            ];
            let optional = [
                record.dew_point.map(|value| value.get::<degree_celsius>()),
                record.pressure.map(|value| value.get::<pascal>()),
                record.extraterrestrial_horizontal.map(|value| value.get::<watt_per_square_meter>()),
                record.extraterrestrial_normal.map(|value| value.get::<watt_per_square_meter>()),
                record.infrared.map(|value| value.get::<watt_per_square_meter>()),
                record.global_illuminance.map(|value| value.get::<lux>()),
                record.direct_illuminance.map(|value| value.get::<lux>()),
                record.diffuse_illuminance.map(|value| value.get::<lux>()),
                record.zenith_luminance.map(|value| value.get::<candela_per_square_meter>()),
                record.wind_direction.map(|value| value.get::<degree>()),
                record.wind_speed.map(|value| value.get::<meter_per_second>()),
                record.total_sky_cover.map(|value| value.get::<ratio>()),
                record.opaque_sky_cover.map(|value| value.get::<ratio>()),
                record.visibility.map(|value| value.get::<kilometer>()),
                record.precipitable_water.map(|value| value.get::<millimeter>()),
                record.aerosol_optical_depth.map(|value| value.get::<ratio>()),
                record.snow_depth.map(|value| value.get::<centimeter>()),
                record.since_snowfall.map(|value| value.get::<time_day>()),
                record.albedo.map(|value| value.get::<ratio>()),
                record.precipitation.map(|value| value.get::<millimeter>()),
                record.precipitation_period.map(|value| value.get::<time_hour>()),
            ];
            let (flags, weather, ceiling, expected_optional) = match self.regime {
                Regime::Easy => (None, None, None, [None; 21]),
                Regime::Hard => (
                    Some("A7,B8"),
                    Some([0, 1, 2, 3, 4, 5, 6, 7, 8]),
                    Some(Ceiling::Height(Length::new::<meter>(1450.0))),
                    [expected[0] - 5.0, 84_900.0, 101.0, 902.0, 311.0, 32_000.0, 41_000.0, 23_000.0, 4567.0, 270.0, 3.7, 0.8, 0.5, 12.5, 21.0, 0.125, 7.0, 3.0, 0.23, 4.5, 2.0].map(Some),
                ),
            };
            (record.flags.as_deref() == flags && record.present_weather == weather && record.ceiling == ceiling).then_some(()).ok_or(Failure::Oracle(Oracle::EpwMetadata))?;
            record.interval.start.as_second().hash(&mut hasher);
            expected_start.as_second().hash(&mut oracle);
            record.flags.as_deref().hash(&mut hasher);
            flags.hash(&mut oracle);
            record.present_weather.hash(&mut hasher);
            weather.hash(&mut oracle);
            for (found, stated) in iter::zip(iter::chain(readings, optional), iter::chain(expected.map(Some), expected_optional)) {
                let agrees = match (found, stated) {
                    (Some(value), Some(wanted)) => (value - wanted).abs() < 1.0e-9,
                    (None, None) => true,
                    _ => false,
                };
                agrees.then_some(()).ok_or(Failure::Oracle(Oracle::EpwNumeric))?;
                hasher.write_u8(u8::from(found.is_some()));
                oracle.write_u8(u8::from(stated.is_some()));
                hasher.write(found.map(|value| (value * 1.0e6).round().to_le_bytes()).as_slice().as_flattened());
                oracle.write(stated.map(|value| (value * 1.0e6).round().to_le_bytes()).as_slice().as_flattened());
            }
        }
        let digest = hasher.finish();
        assert_digest(oracle.finish(), digest)?;
        Ok(digest)
    }
}

#[derive(Debug, Clone, Copy)]
struct ComfortInput {
    indoor: Conditions,
    outdoor: Conditions,
    wind: Velocity,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct ComfortReading {
    temperature: ThermodynamicTemperature,
    stress: StressCategory,
    vote: PmvPpdResult,
}

#[derive(Debug)]
pub(crate) struct Comfort {
    inputs: Vec<ComfortInput>,
}

impl Comfort {
    pub(crate) fn new(regime: Regime, count: u32) -> Self {
        let conditions = |[air, radiant, wind, humidity]: [f64; 4]| Conditions {
            dry_bulb: ThermodynamicTemperature::new::<degree_celsius>(air),
            mean_radiant: ThermodynamicTemperature::new::<degree_celsius>(radiant),
            air_speed: Velocity::new::<meter_per_second>(wind),
            relative_humidity: Ratio::new::<ratio>(humidity),
            pressure: None,
        };
        let intensity = match regime {
            Regime::Easy => 0.5,
            Regime::Hard => 1.0,
        };
        Self {
            inputs: (0..count)
                .map(|hour| {
                    let daily = intensity * (TAU * f64::from(hour % 24) / 24.0).sin();
                    let season = intensity * (TAU * f64::from(hour) / f64::from(count)).sin();
                    let indoor =
                        if hour == 0 { [23.0, 21.0, 0.24, 0.4] } else { [2.0_f64.mul_add(season, 23.0), 2.0_f64.mul_add(daily, 23.0), 0.1_f64.mul_add(daily, 0.24), 0.1_f64.mul_add(season, 0.5)] };
                    let outdoor = match hour {
                        0 => [35.0, 45.0, 0.1, 0.5],
                        1 => [-30.5, 19.9, 0.1, 0.84],
                        _ => [13.0_f64.mul_add(season, 18.0), 5.0_f64.mul_add(daily, 13.0_f64.mul_add(season, 23.0)), 0.1, 0.15_f64.mul_add(season, 0.5)],
                    };
                    ComfortInput {
                        indoor: conditions(indoor),
                        outdoor: conditions(outdoor),
                        wind: Velocity::new::<meter_per_second>(match hour {
                            0 => 1.0,
                            1 => 2.0,
                            _ => 2.0 + daily,
                        }),
                    }
                })
                .collect(),
        }
    }

    pub(crate) fn evaluate(&self) -> Result<Vec<ComfortReading>, Failure> {
        self.inputs
            .iter()
            .map(|input| {
                let (temperature, stress) = utci(input.outdoor, input.wind).ok_or(Failure::Oracle(Oracle::UtciInput))?;
                let vote =
                    pmv(input.indoor, MetabolicRate::from_met(1.2), ClothingInsulation::from_clo(1.054_444_347), Either::Left(PmvPpdIsoOptions { round_output: false, ..PmvPpdIsoOptions::default() }))
                        .ok_or(Failure::Oracle(Oracle::PmvInput))?;
                Ok(ComfortReading { temperature, stress, vote })
            })
            .collect()
    }

    pub(crate) fn verify(&self, found: &[ComfortReading]) -> Result<u64, Failure> {
        let [first, cold, ..] = found else {
            return Err(Failure::Oracle(Oracle::ComfortControls));
        };
        (found.len() == self.inputs.len()
            && (first.temperature.get::<degree_celsius>() - 38.887_683).abs() < 0.01
            && first.stress == StressCategory::VeryStrongHeatStress
            && (first.vote.pmv + 0.16).abs() < 0.012
            && (first.vote.ppd - 6.0).abs() < 0.6
            && (cold.temperature.get::<degree_celsius>() + 21.4).abs() < 0.6
            && cold.stress == StressCategory::StrongColdStress)
            .then_some(())
            .ok_or(Failure::Oracle(Oracle::ComfortReference))?;
        let mut hasher = Xxh3::new();
        for reading in found {
            let ComfortReading { temperature, stress, vote } = *reading;
            let (pmv, ppd, celsius) = (vote.pmv, vote.ppd, temperature.get::<degree_celsius>());
            let expected_ppd = (-95.0_f64).mul_add(0.2179_f64.mul_add(-pmv.powi(2), -0.033_53 * pmv.powi(4)).exp(), 100.0);
            ((-25.0..=55.0).contains(&celsius)
                && (-2.0..=2.0).contains(&pmv)
                && (5.0..=100.0).contains(&ppd)
                && (ppd - expected_ppd).abs() < 1.0e-9
                && StressCategory::from_utci_opt(thermalcomfort::Temperature::from_celsius(celsius)) == Some(stress)
                && vote.compliance.is_none())
            .then_some(())
            .ok_or(Failure::Oracle(Oracle::ComfortBounds))?;
            for value in [celsius, pmv, ppd] {
                hasher.write(&(value * 1.0e6).round().to_le_bytes());
            }
        }
        Ok(hasher.finish())
    }
}

#[derive(Debug)]
pub(crate) struct Grid {
    places: Vec<Place>,
    bytes: Vec<u8>,
    leads: u32,
}

impl Grid {
    pub(crate) fn new(regime: Regime, sites: u32, leads: u32) -> Result<Self, Failure> {
        let width = match regime {
            Regime::Easy => 16_u8,
            Regime::Hard => 64,
        };
        let span = u32::from(width - 1);
        let cells = span.pow(2);
        let places = (0..sites)
            .map(|index| {
                let cell = index * 13 % cells;
                let row_offset = f64::from(index / cells % 7 + 1) / 8.0;
                let column_offset = f64::from(index % 7 + 1) / 8.0;
                Ok(Place {
                    position: Position::try_new(Angle::new::<degree>(f64::from(cell / span) + row_offset), Angle::new::<degree>(f64::from(cell % span) + column_offset))?,
                    elevation: Elevation::try_new(Length::new::<meter>(0.0))?,
                    zone: TimeZone::UTC,
                })
            })
            .collect::<Result<Vec<_>, Failure>>()?;
        let bytes = (1..=leads)
            .map(|lead| -> Result<Vec<u8>, Failure> {
                let side = u32::from(width);
                let points = side.pow(2);
                let last = (side - 1) * 1_000_000;
                let date = [2024_u16.to_be_bytes().to_vec(), vec![1, 1, 0, 0, 0]].concat();
                let section = |number: u8, payload: Vec<u8>| -> Result<Vec<u8>, Failure> { Ok([u32::try_from(payload.len() + 5)?.to_be_bytes().to_vec(), vec![number], payload].concat()) };
                let increments = (0..width).flat_map(|row| (0..width).map(move |column| row + 2 * column)).collect::<Vec<_>>();
                let grid = [
                    vec![0],
                    points.to_be_bytes().to_vec(),
                    vec![0, 0],
                    0_u16.to_be_bytes().to_vec(),
                    vec![6],
                    vec![255; 15],
                    side.to_be_bytes().repeat(2),
                    0_u32.to_be_bytes().to_vec(),
                    u32::MAX.to_be_bytes().to_vec(),
                    0_u32.to_be_bytes().repeat(2),
                    vec![0b0011_0000],
                    last.to_be_bytes().repeat(2),
                    1_000_000_u32.to_be_bytes().repeat(2),
                    vec![0b0100_0000],
                ]
                .concat();
                let reference = 270.0_f32 + f32::from(u16::try_from(lead)?) / 8.0;
                let payload = [
                    section(1, [vec![0, 7, 0, 0, 35, 0, 1], date, vec![0, 1]].concat())?,
                    section(3, grid)?,
                    section(
                        4,
                        [vec![0, 0], 0_u16.to_be_bytes().to_vec(), vec![0, 0, 2, 0, 1, 0, 0, 0, 1], lead.to_be_bytes().to_vec(), vec![103, 0], 2_u32.to_be_bytes().to_vec(), vec![255; 6]].concat(),
                    )?,
                    section(5, [points.to_be_bytes().to_vec(), vec![0, 0], reference.to_be_bytes().to_vec(), vec![0x80, 3, 0, 0, 8, 0]].concat())?,
                    section(6, vec![255])?,
                    section(7, increments)?,
                    b"7777".to_vec(),
                ]
                .concat();
                Ok([b"GRIB\0\0\0\x02".to_vec(), u64::try_from(payload.len() + 16)?.to_be_bytes().to_vec(), payload].concat())
            })
            .collect::<Result<Vec<_>, _>>()?
            .concat();
        Ok(Self { places, bytes, leads })
    }

    pub(crate) fn evaluate(&self) -> Result<Vec<Sampled>, Failure> { Ok(gridded::read(&self.places, [Cursor::new(self.bytes.as_slice())])?) }

    pub(crate) fn verify(&self, found: &[Sampled]) -> Result<u64, Failure> {
        (found.len() == self.places.len()).then_some(()).ok_or(Failure::Oracle(Oracle::GribSiteCount))?;
        let start: Timestamp = "2024-01-01T00:00:00Z".parse()?;
        let mut hasher = Xxh3::new();
        let mut oracle = Xxh3::new();
        for (sample, place) in iter::zip(found, &self.places) {
            let series = sample.members.get(&None).ok_or(Failure::Oracle(Oracle::GribMember))?;
            let observed_place: &Place = series.as_ref();
            let hours: &[Hour] = series.as_ref();
            (sample.members.len() == 1 && sample.surface.is_none() && observed_place == place && hours.len() == usize::try_from(self.leads)?)
                .then_some(())
                .ok_or(Failure::Oracle(Oracle::GribIdentity))?;
            for (hour, lead) in iter::zip(hours, 1..=self.leads) {
                let end = start.checked_add(SignedDuration::from_hours(i64::from(lead)))?;
                let expected = 270.0 + 2.0_f64.mul_add(place.position.longitude().get::<degree>(), f64::from(lead) + place.position.latitude().get::<degree>()) / 8.0;
                let got = hour.dry_bulb.ok_or(Failure::Oracle(Oracle::GribTemperature))?.get::<kelvin>();
                (hour.interval.end == end && hour.interval.start == end.checked_sub(SignedDuration::from_hours(1))? && (got - expected).abs() < 1.0e-8)
                    .then_some(())
                    .ok_or(Failure::Oracle(Oracle::GribAffineField))?;
                hasher.write(&(got * 1.0e6).round().to_le_bytes());
                oracle.write(&(expected * 1.0e6).round().to_le_bytes());
            }
        }
        let digest = hasher.finish();
        assert_digest(oracle.finish(), digest)?;
        Ok(digest)
    }
}
