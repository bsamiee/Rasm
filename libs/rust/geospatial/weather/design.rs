use core::f64::consts::PI;

use csv::StringRecord;
use itertools::Itertools as _;
use jiff::civil;
use nalgebra::Vector2;
use rasm_site::Place;
use serde::{Deserialize, Serialize, Serializer};
use serde_with::de::DeserializeAsWrap;
use serde_with::ser::SerializeAsWrap;
use serde_with::serde_as;
use statrs::consts::EULER_MASCHERONI;
use statrs::distribution::{ContinuousCDF as _, Gumbel};
use statrs::statistics::{Accumulate as _, OnlineVariance};
use uom::si::angle::degree;
use uom::si::available_energy::{joule_per_kilogram, kilojoule_per_kilogram};
use uom::si::f64::{Angle, AvailableEnergy, Frequency, Ratio, TemperatureInterval, ThermodynamicTemperature, Time, Velocity};
use uom::si::frequency::cycle_per_hour;
use uom::si::ratio::{part_per_thousand, ratio};
use uom::si::thermodynamic_temperature::{degree_celsius, kelvin};
use uom::si::velocity::meter_per_second;
use uom::si::{temperature_interval, time};

use crate::comfort::{Psychrometrics, psychrometrics};
use crate::epw::Stated;
use crate::series::{bearing, heading, local, quantile, weighted};
use crate::{Hour, Hours, WeatherError};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DESIGN_CONDITIONS]

#[derive(Debug, Clone, PartialEq)]
pub struct Design {
    pub source: String,
    pub edition: Edition,
    pub heating: Heating,
    pub cooling: Cooling,
    pub extremes: Extremes,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Edition {
    Ashrae2009 { hours: Option<Time> },
    Ashrae2017 { minimum_wet_bulb: Option<ThermodynamicTemperature> },
    Ashrae2021 { shielding: Option<Frequency> },
    Ashrae2025 { shielding: Option<Frequency>, wet_bulb: Annual },
}

#[serde_as]
#[derive(Debug, Clone, Copy, PartialEq, Deserialize, Serialize)]
pub struct Humidification {
    #[serde_as(as = "Option<Stated<degree_celsius>>")]
    pub dew_point: Option<ThermodynamicTemperature>,
    #[serde_as(as = "Option<Stated<part_per_thousand>>")]
    pub humidity_ratio: Option<Ratio>,
    #[serde_as(as = "Option<Stated<degree_celsius>>")]
    pub dry_bulb: Option<ThermodynamicTemperature>,
}

#[serde_as]
#[derive(Debug, Clone, Copy, PartialEq, Deserialize, Serialize)]
pub struct Heating {
    pub month: Option<i8>,
    #[serde_as(as = "[Option<Stated<degree_celsius>>; 2]")]
    pub dry_bulb: [Option<ThermodynamicTemperature>; 2],
    pub humidification: [Humidification; 2],
    #[serde_as(as = "[(Option<Stated<meter_per_second>>, Option<Stated<degree_celsius>>); 2]")]
    pub wind: [(Option<Velocity>, Option<ThermodynamicTemperature>); 2],
    #[serde_as(as = "(Option<Stated<meter_per_second>>, Option<Stated<degree>>)")]
    pub coincident: (Option<Velocity>, Option<Angle>),
}

#[serde_as]
#[derive(Debug, Clone, Copy, PartialEq, Deserialize, Serialize)]
pub struct Cooling {
    pub month: Option<i8>,
    #[serde_as(as = "Option<Stated<temperature_interval::degree_celsius>>")]
    pub range: Option<TemperatureInterval>,
    #[serde_as(as = "[(Option<Stated<degree_celsius>>, Option<Stated<degree_celsius>>); 3]")]
    pub dry_bulb: [(Option<ThermodynamicTemperature>, Option<ThermodynamicTemperature>); 3],
    #[serde_as(as = "[(Option<Stated<degree_celsius>>, Option<Stated<degree_celsius>>); 3]")]
    pub wet_bulb: [(Option<ThermodynamicTemperature>, Option<ThermodynamicTemperature>); 3],
    #[serde_as(as = "(Option<Stated<meter_per_second>>, Option<Stated<degree>>)")]
    pub coincident: (Option<Velocity>, Option<Angle>),
    pub dehumidification: [Humidification; 3],
    #[serde_as(as = "[(Option<Stated<kilojoule_per_kilogram>>, Option<Stated<degree_celsius>>); 3]")]
    pub enthalpy: [(Option<AvailableEnergy>, Option<ThermodynamicTemperature>); 3],
}

#[serde_as]
#[derive(Debug, Clone, Copy, PartialEq, Deserialize, Serialize)]
pub struct Annual {
    #[serde_as(as = "[Option<Stated<degree_celsius>>; 2]")]
    pub mean: [Option<ThermodynamicTemperature>; 2],
    #[serde_as(as = "[Option<Stated<temperature_interval::degree_celsius>>; 2]")]
    pub deviation: [Option<TemperatureInterval>; 2],
    #[serde_as(as = "[[Option<Stated<degree_celsius>>; 2]; 4]")]
    pub returns: [[Option<ThermodynamicTemperature>; 2]; 4],
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Extremes {
    pub wind: [Option<Velocity>; 3],
    pub wet_bulb: Option<ThermodynamicTemperature>,
    pub dry_bulb: Annual,
}

// --- [EPW_RECORDS]

#[derive(Deserialize, Serialize)]
enum Heading {
    Heating,
    Cooling,
    Extremes,
}

#[serde_as]
#[derive(Deserialize, Serialize)]
struct DesignRow<'record, Lead, Shield, Extra, Tail> {
    count: u8,
    source: &'record str,
    lead: Lead,
    heating: (Heading, Heating),
    shielding: Shield,
    cooling: (Heading, Cooling, Extra),
    extremes: Heading,
    #[serde_as(as = "[Option<Stated<meter_per_second>>; 3]")]
    wind: [Option<Velocity>; 3],
    tail: Tail,
}

pub(super) struct Encoded<'design>(pub(super) Option<&'design Design>);

impl Serialize for Encoded<'_> {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where S: Serializer {
        match self.0 {
            None => 0_u8.serialize(serializer),
            Some(Design { source, edition, heating, cooling, extremes: Extremes { wind, wet_bulb, dry_bulb } }) => {
                macro_rules! encoded {
                    ($lead:expr, $shielding:expr, $extra:expr, $tail:expr) => {
                        DesignRow {
                            count: 1,
                            source,
                            lead: $lead,
                            heating: (Heading::Heating, *heating),
                            shielding: $shielding,
                            cooling: (Heading::Cooling, *cooling, $extra),
                            extremes: Heading::Extremes,
                            wind: *wind,
                            tail: $tail,
                        }
                        .serialize(serializer)
                    };
                }
                let wet = SerializeAsWrap::<_, Option<Stated<degree_celsius>>>::new(wet_bulb);
                match edition {
                    Edition::Ashrae2009 { hours } => encoded!([""], [(); 0], SerializeAsWrap::<_, Option<Stated<time::hour>>>::new(hours), (wet, dry_bulb)),
                    Edition::Ashrae2017 { minimum_wet_bulb: None } => encoded!([""], [(); 0], wet, dry_bulb),
                    Edition::Ashrae2017 { minimum_wet_bulb } => encoded!([""], [(); 0], wet, (dry_bulb, SerializeAsWrap::<_, Option<Stated<degree_celsius>>>::new(minimum_wet_bulb))),
                    Edition::Ashrae2021 { shielding } => encoded!([""], SerializeAsWrap::<_, Option<Stated<cycle_per_hour>>>::new(shielding), wet, dry_bulb),
                    Edition::Ashrae2025 { shielding, wet_bulb: annual } => encoded!([""; 0], SerializeAsWrap::<_, Option<Stated<cycle_per_hour>>>::new(shielding), wet, (dry_bulb, annual)),
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CALCULATION]

pub fn computed<S>(hours: &Hours<S>, source: String, coincidence: Ratio) -> Result<Design, WeatherError>
where S: AsRef<Place> {
    const HEATING: [f64; 2] = [0.004, 0.01];
    const COOLING: [f64; 3] = [0.996, 0.99, 0.98];
    const WIND: [f64; 3] = [0.99, 0.975, 0.95];
    const RETURNS: [f64; 4] = [5.0, 10.0, 20.0, 50.0];
    fn ranked<'sample, T>(within: impl IntoIterator<Item = &'sample T>, field: impl Fn(&T) -> Option<f64>) -> Vec<(f64, &'sample T)>
    where T: 'sample {
        within.into_iter().filter_map(|sample| field(sample).map(|value| (value, sample))).sorted_by(|(left, _), (right, _)| left.total_cmp(right)).collect()
    }
    fn window<'sample, 'view, T>(ranked: &'view [(f64, &'sample T)], share: f64, band: f64) -> &'view [(f64, &'sample T)] {
        let count = ranked.len() as f64;
        let [low, high] = [share - band, share + band].map(|bound| (bound.clamp(0.0, 1.0) * count).to_int_saturating::<usize>());
        let low = low.min(ranked.len().saturating_sub(1));
        &ranked[low..high.max(low + 1).min(ranked.len())]
    }
    fn average<'sample, T>(within: impl IntoIterator<Item = &'sample T>, field: impl Fn(&T) -> Option<f64>) -> Option<f64>
    where T: 'sample {
        weighted(within.into_iter().filter_map(|sample| field(sample).map(|value| (value, 1.0))))
    }
    fn coincident<T>(within: &[(f64, &T)], share: f64, band: f64, other: impl Fn(&T) -> Option<f64>) -> Option<f64> { average(window(within, share, band).iter().map(|&(_, sample)| sample), other) }

    let band = coincidence.get::<ratio>();
    let samples = hours
        .records
        .iter()
        .map(|hour| -> Result<_, WeatherError> {
            let state = hour.dry_bulb.zip(hour.relative_humidity).zip(hour.pressure).map(|((air, humidity), pressure)| psychrometrics(air, humidity, pressure)).transpose()?.flatten();
            Ok((local(hours, hour), hour, state))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let dry_bulb = |sample: &(civil::DateTime, &Hour, Option<Psychrometrics>)| sample.1.dry_bulb.map(|value| value.value);
    let wet_bulb = |sample: &(civil::DateTime, &Hour, Option<Psychrometrics>)| sample.2.map(|state| state.wet_bulb.value);
    let dew_point = |sample: &(civil::DateTime, &Hour, Option<Psychrometrics>)| sample.2.and_then(|state| state.dew_point).map(|value| value.value);
    let humidity_ratio = |sample: &(civil::DateTime, &Hour, Option<Psychrometrics>)| sample.2.map(|state| state.humidity_ratio.value);
    let enthalpy = |sample: &(civil::DateTime, &Hour, Option<Psychrometrics>)| sample.2.map(|state| state.enthalpy.value);
    let speed = |sample: &(civil::DateTime, &Hour, Option<Psychrometrics>)| sample.1.wind_speed.map(|value| value.value);
    let [dry, wet, dew, energy, winds] = [dry_bulb, wet_bulb, dew_point, enthalpy, speed].map(|field| ranked(&samples, field));
    let level = |ranked: &[(f64, _)], share| quantile(ranked.len().strict_cast::<u64>(), share, |index| ranked[index.strict_cast::<usize>()].0);
    let temperature = |value: Option<f64>| value.map(ThermodynamicTemperature::new::<kelvin>);
    let velocity = |value: Option<f64>| value.map(Velocity::new::<meter_per_second>);
    let prevailing = |share: f64| {
        let (toward, count) =
            window(&dry, share, band).iter().filter_map(|&(_, sample)| sample.1.wind_direction.map(heading)).fold((Vector2::zeros(), 0_usize), |(sum, count), direction| (sum + direction, count + 1));
        (toward.norm() > f64::EPSILON * count as f64).then(|| bearing(toward))
    };

    let monthly = samples.iter().into_group_map_by(|sample| sample.0.month());
    let (coldest, hottest) = monthly
        .iter()
        .filter_map(|(&month, within)| average(within.iter().copied(), dry_bulb).map(|mean| (month, mean)))
        .minmax_by(|(left_month, colder), (right_month, warmer)| colder.total_cmp(warmer).then(left_month.cmp(right_month)))
        .into_option()
        .map(|((coldest, _), (hottest, _))| (coldest, hottest))
        .unzip();
    let within = |month: Option<i8>| month.and_then(|month| monthly.get(&month)).map_or(&[][..], Vec::as_slice);
    let cold_wind = ranked(within(coldest).iter().copied(), speed);
    let range = within(hottest)
        .iter()
        .copied()
        .into_group_map_by(|sample| sample.0.date())
        .into_iter()
        .sorted_by_key(|&(date, _)| date)
        .filter_map(|(_, day)| day.into_iter().filter_map(dry_bulb).minmax_by(f64::total_cmp).into_option())
        .map(|(low, high)| (high - low, 1.0));
    let humidification = |share: f64| Humidification {
        dew_point: temperature(level(&dew, share)),
        humidity_ratio: coincident(&dew, share, band, humidity_ratio).map(Ratio::new::<ratio>),
        dry_bulb: temperature(coincident(&dew, share, band, dry_bulb)),
    };

    let extremes = samples
        .iter()
        .filter_map(|sample| dry_bulb(sample).map(|air| (sample.0.year(), [air; 2])))
        .into_grouping_map()
        .reduce(|[low, high], _, [air, _]| [low.min(air), high.max(air)])
        .into_iter()
        .sorted_by_key(|&(year, _)| year)
        .fold([OnlineVariance::default(), OnlineVariance::default()], |[highs, lows], (_, [low, high])| [highs.push(high), lows.push(low)]);
    let means = extremes.each_ref().map(OnlineVariance::mean);
    let spreads = extremes.each_ref().map(OnlineVariance::std_dev);
    let distributions = core::array::from_fn(|index| {
        let direction = [1.0, -1.0][index];
        let mean = means[index]?;
        let scale = spreads[index]? * (6.0_f64.sqrt() / PI);
        Some((mean, direction, Gumbel::new(scale.mul_add(-EULER_MASCHERONI, direction * mean), scale).ok()))
    });
    let returned = |period: f64| {
        distributions.map(|distribution| {
            let (mean, direction, fitted) = distribution?;
            let return_level = fitted.map_or(mean, |fitted| direction * fitted.inverse_cdf((period - 1.0) / period));
            Some(ThermodynamicTemperature::new::<kelvin>(return_level))
        })
    };

    Ok(Design {
        source,
        edition: Edition::Ashrae2021 { shielding: None },
        heating: Heating {
            month: coldest,
            dry_bulb: HEATING.map(|share| temperature(level(&dry, share))),
            humidification: HEATING.map(humidification),
            wind: HEATING.map(|share| 1.0 - share).map(|share| (velocity(level(&cold_wind, share)), temperature(coincident(&cold_wind, share, band, dry_bulb)))),
            coincident: (velocity(coincident(&dry, HEATING[0], band, speed)), prevailing(HEATING[0])),
        },
        cooling: Cooling {
            month: hottest,
            range: weighted(range).map(TemperatureInterval::new::<temperature_interval::kelvin>),
            dry_bulb: COOLING.map(|share| (temperature(level(&dry, share)), temperature(coincident(&dry, share, band, wet_bulb)))),
            wet_bulb: COOLING.map(|share| (temperature(level(&wet, share)), temperature(coincident(&wet, share, band, dry_bulb)))),
            coincident: (velocity(coincident(&dry, COOLING[0], band, speed)), prevailing(COOLING[0])),
            dehumidification: COOLING.map(humidification),
            enthalpy: COOLING.map(|share| (level(&energy, share).map(AvailableEnergy::new::<joule_per_kilogram>), temperature(coincident(&energy, share, band, dry_bulb)))),
        },
        extremes: Extremes {
            wind: WIND.map(|share| velocity(level(&winds, share))),
            wet_bulb: temperature(wet.last().map(|&(value, _)| value)),
            dry_bulb: Annual { mean: means.map(temperature), deviation: spreads.map(|spread| spread.map(TemperatureInterval::new::<temperature_interval::kelvin>)), returns: RETURNS.map(returned) },
        },
    })
}

#[must_use]
pub fn profile(peak: ThermodynamicTemperature, range: TemperatureInterval) -> [ThermodynamicTemperature; 24] {
    const RANGE_FRACTIONS: [f64; 24] = [0.88, 0.92, 0.95, 0.98, 1.0, 0.98, 0.91, 0.74, 0.55, 0.38, 0.23, 0.13, 0.05, 0.0, 0.0, 0.06, 0.14, 0.24, 0.39, 0.5, 0.59, 0.68, 0.75, 0.82];
    RANGE_FRACTIONS.map(|fraction| peak - range * fraction)
}

// --- [EPW_CODEC]

pub(crate) fn decode(record: &StringRecord) -> Result<Option<Design>, csv::Error> {
    let missing = |field: &str| matches!(field, "N/A" | "N_A");
    let normalized = record.iter().any(missing).then(|| {
        let mut normalized = record
            .iter()
            .map(|field| match field {
                absent if missing(absent) => "",
                value => value,
            })
            .collect::<StringRecord>();
        normalized.set_position(record.position().cloned());
        normalized
    });
    let record = normalized.as_ref().unwrap_or(record);
    macro_rules! measure {
        ($quantity:ty, $unit:ty) => { DeserializeAsWrap<Option<$quantity>, Option<Stated<$unit>>> };
    }
    macro_rules! decoded {
        ($columns:literal, $shield:ty, $extra:ty, $tail:ty; $fields:pat => $edition:expr) => {{
            let row = record.deserialize::<DesignRow<'_, [&str; $columns], $shield, $extra, $tail>>(None)?;
            let DesignRow { source, heating: (_, heating), shielding, cooling: (_, cooling, extra), wind, tail, .. } = row;
            let $fields = (shielding, extra, tail);
            let (edition, wet_bulb, dry_bulb) = $edition;
            Ok(Some(Design { source: source.to_owned(), edition, heating, cooling, extremes: Extremes { wind, wet_bulb: wet_bulb.into_inner(), dry_bulb } }))
        }};
    }
    match (record.deserialize::<Option<u8>>(None)?, record.len(), record.get(19) == Some("Cooling"), record.get(1).is_some_and(|source| source.contains("2017"))) {
        (None | Some(0), ..) => Ok(None),
        (Some(_), 69, true, false) => decoded!(1, [(); 0], measure!(Time, time::hour), (measure!(ThermodynamicTemperature, degree_celsius), Annual);
            (_, hours, (wet, dry)) => (Edition::Ashrae2009 { hours: hours.into_inner() }, wet, dry)),
        (Some(_), 68, ..) => decoded!(1, [(); 0], measure!(ThermodynamicTemperature, degree_celsius), Annual;
            (_, wet, dry) => (Edition::Ashrae2017 { minimum_wet_bulb: None }, wet, dry)),
        (Some(_), 69, true, true) => decoded!(1, [(); 0], measure!(ThermodynamicTemperature, degree_celsius), (Annual, measure!(ThermodynamicTemperature, degree_celsius));
            (_, wet, (dry, minimum)) => (Edition::Ashrae2017 { minimum_wet_bulb: minimum.into_inner() }, wet, dry)),
        (Some(_), 69, ..) => decoded!(1, measure!(Frequency, cycle_per_hour), measure!(ThermodynamicTemperature, degree_celsius), Annual;
            (shielding, wet, dry) => (Edition::Ashrae2021 { shielding: shielding.into_inner() }, wet, dry)),
        (Some(_), ..) => decoded!(0, measure!(Frequency, cycle_per_hour), measure!(ThermodynamicTemperature, degree_celsius), (Annual, Annual);
            (shielding, wet, (dry, annual)) => (Edition::Ashrae2025 { shielding: shielding.into_inner(), wet_bulb: annual }, wet, dry)),
    }
}
