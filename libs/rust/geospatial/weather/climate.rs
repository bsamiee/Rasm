use core::hash::Hash;
use core::iter;
use core::num::NonZero;
use core::ops::Mul;
use core::range::RangeInclusive;
use std::collections::BTreeMap;

use either::Either;
use itertools::Itertools as _;
use jiff::civil;
use ndarray::Array2;
use rasm_site::Place;
use rasm_site::solar::dome::sector;
use statrs::statistics::Statistics as _;
use thermalcomfort::environment::{RunningMeanOutdoorTemperatureOptions, ScaleWindSpeedLogOptions, running_mean_outdoor_temperature, scale_wind_speed_log};
use thermalcomfort::{Speed, Temperature};
use uom::si::f64::{Length, Ratio, TemperatureInterval, ThermodynamicTemperature, Time, Velocity};
use uom::si::length::meter;
use uom::si::ratio::ratio;
use uom::si::time::second;
use uom::si::velocity::meter_per_second;
use uom::si::{self, Quantity, SI, temperature_interval};
use validated::Validated;

use crate::epw::{Day, Kind, Period};
use crate::series::{length, quantile, weighted};
use crate::{Hour, HourDefect, Hours, Refusal, WeatherError, local, measure, positive, quantity, redated, refused, zone};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DegreeDays {
    Heating,
    Cooling,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DegreeDayMethod {
    MeanTemperature,
    Integration,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Statistic {
    Mean,
    Sum,
    Quantile(Ratio),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Rose {
    pub calm: Time,
    pub frequency: Array2<Time>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Terrain {
    Country,
    Suburbs,
    City,
    Ocean,
    Stated { exponent: f64, thickness: Length },
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Profile {
    Power {
        site: Terrain,
        station: Terrain = Terrain::Country,
    },
    Logarithmic {
        roughness: Length,
        displacement: Length,
    },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<S> Hours<S>
where S: AsRef<Place>
{
    // --- [SUMMARIES]

    pub fn summary<K, D>(
        &self,
        key: impl Fn(civil::DateTime, &Hour) -> Option<K>,
        field: impl Fn(&Hour) -> Option<Quantity<D, SI<f64>, f64>>,
        statistic: Statistic,
    ) -> Result<BTreeMap<K, Quantity<D, SI<f64>, f64>>, WeatherError>
    where
        K: Ord + Hash,
        D: si::Dimension + ?Sized,
    {
        refused(match statistic {
            Statistic::Quantile(tau) => (!(0.0..=1.0).contains(&tau.get::<ratio>())).then_some(Refusal::Quantile(tau)),
            Statistic::Mean | Statistic::Sum => None,
        })?;
        let percentile = |mut readings: Vec<(f64, f64)>, tau: Ratio| {
            let step = readings.iter().map(|&(_, weight)| weight).reduce(f64::min)?.max(1.0);
            readings.sort_unstable_by(|(left, _), (right, _)| left.total_cmp(right));
            let ranks = readings
                .into_iter()
                .scan(0, |count, (value, time)| {
                    *count += (time / step).round().max(1.0).to_int_saturating::<u64>();
                    Some((value, *count))
                })
                .collect_vec();
            quantile(ranks.last()?.1, tau.get::<ratio>(), |index| ranks[ranks.partition_point(|&(_, end)| end <= index)].0)
        };
        grouped(self.readings(key, field, |_| None), |readings| {
            match statistic {
                Statistic::Mean => weighted(readings),
                Statistic::Sum => Some(readings.into_iter().map(|(value, _)| value).sum()),
                Statistic::Quantile(tau) => percentile(readings, tau),
            }
            .map(measure)
        })
    }

    pub fn integral<K, D, P>(
        &self,
        key: impl Fn(civil::DateTime, &Hour) -> Option<K>,
        field: impl Fn(&Hour) -> Option<Quantity<D, SI<f64>, f64>>,
    ) -> Result<BTreeMap<K, Quantity<P, SI<f64>, f64>>, WeatherError>
    where
        K: Ord + Hash,
        D: si::Dimension + ?Sized,
        P: si::Dimension + ?Sized,
        Quantity<D, SI<f64>, f64>: Mul<Time, Output = Quantity<P, SI<f64>, f64>>,
    {
        self.summary(key, |hour| field(hour).map(|quantity| quantity * Time::new::<second>(length(hour.interval).as_secs_f64())), Statistic::Sum)
    }

    pub fn degree_days<K>(
        &self,
        key: impl Fn(civil::Date) -> Option<K>,
        base: ThermodynamicTemperature,
        kind: DegreeDays,
        method: DegreeDayMethod,
    ) -> Result<BTreeMap<K, <TemperatureInterval as Mul<Time>>::Output>, WeatherError>
    where
        K: Ord + Hash,
    {
        let excess = |temperature: f64, weight: f64| {
            let difference = match kind {
                DegreeDays::Heating => base.value - temperature,
                DegreeDays::Cooling => temperature - base.value,
            };
            TemperatureInterval::new::<temperature_interval::kelvin>(difference.max(0.0)) * Time::new::<second>(weight)
        };
        refused((!base.is_finite()).then_some(Refusal::Base(base)))?;
        Ok(self
            .daily(key, |day| match method {
                DegreeDayMethod::MeanTemperature => {
                    let total = day.iter().map(|&(_, weight)| weight).sum();
                    weighted(day.iter().copied()).map(|mean| excess(mean, total))
                }
                DegreeDayMethod::Integration => Some(day.iter().map(|&(temperature, weight)| excess(temperature, weight)).sum()),
            })?
            .into_iter()
            .into_grouping_map()
            .sum()
            .into_iter()
            .collect())
    }

    pub fn running_mean(&self, days: NonZero<usize>, options: RunningMeanOutdoorTemperatureOptions) -> Result<Vec<(civil::Date, ThermodynamicTemperature)>, WeatherError> {
        refused((!(0.0..=1.0).contains(&options.alpha)).then_some(Refusal::Alpha(options.alpha)))?;
        Ok(self
            .daily(Some, weighted)?
            .chunk_by(|(earlier, _), (later, _)| earlier.tomorrow().is_ok_and(|next| next == *later))
            .flat_map(|run| {
                let recent = run.iter().rev().map(|&(_, mean)| Temperature::from_kelvin(mean)).collect_vec();
                run.iter().enumerate().skip(1).map(move |(index, &(date, _))| (date, quantity(running_mean_outdoor_temperature(&recent[run.len() - index..][..days.get().min(index)], options))))
            })
            .collect())
    }

    // --- [TYPICAL]

    pub fn typical(&self, year: i16) -> Result<(Self, Vec<Period>), WeatherError>
    where S: Clone {
        const CANDIDATES: usize = 3;
        const WEEK: usize = 7;
        fn time_weighted<'hour, I>(hours: I, field: fn(&Hour) -> Option<f64>) -> Option<f64>
        where I: IntoIterator<Item = &'hour Hour> {
            weighted(hours.into_iter().filter_map(|hour| field(hour).map(|value| (value, length(hour.interval).as_secs_f64()))))
        }
        fn ranks<T>(dates: &[T], years: &[(i16, Vec<&T>)], field: impl Fn(&T) -> Option<f64>) -> Vec<usize> {
            let all = dates.iter().filter_map(&field).sorted_by(f64::total_cmp).collect_vec();
            let distances = years
                .iter()
                .map(|(_, dated)| {
                    let own = dated.iter().copied().filter_map(&field).sorted_by(f64::total_cmp).collect_vec();
                    let count = (own.len() + 1) as f64;
                    own.into_iter()
                        .enumerate()
                        .map(|(index, value)| {
                            let expected = all.partition_point(|&stated| stated <= value) as f64 / (all.len() + 1) as f64;
                            ((index + 1) as f64 / count - expected).abs()
                        })
                        .reduce(core::ops::Add::add)
                })
                .collect_vec();
            let ordered = distances.iter().flatten().copied().sorted_by(f64::total_cmp).collect_vec();
            distances.into_iter().map(|own| own.map_or(ordered.len(), |own| ordered.partition_point(|&other| other < own))).collect()
        }
        let parameters @ [dry_bulb, _, _]: [fn(&Hour) -> Option<f64>; _] =
            [|hour| hour.dry_bulb.map(|value| value.value), |hour| hour.global_irradiance.map(|value| value.value), |hour| hour.relative_humidity.map(|value| value.value)];
        let wind = |hour: &Hour| hour.wind_speed.map(|value| value.value);
        let calendar = self
            .records
            .iter()
            .into_group_map_by(|hour| local(self, hour).date())
            .into_iter()
            .map(|(date, day)| (date, parameters.map(|field| time_weighted(day.iter().copied(), field)), day))
            .sorted_by_key(|&(date, ..)| date)
            .into_group_map_by(|(date, ..)| date.month());
        let chosen = (1..=12_i8)
            .map(|month| {
                let dates = calendar.get(&month).ok_or(Refusal::Typical(month))?;
                let years = dates.iter().into_group_map_by(|(date, ..)| date.year()).into_iter().sorted_by_key(|&(source, _)| source).collect_vec();
                let ranks = (0..parameters.len()).map(|parameter| ranks(dates, &years, |(_, means, _)| means[parameter])).collect_vec();
                let long_term = time_weighted(dates.iter().flat_map(|(_, _, day)| day.iter().copied()), wind);
                years
                    .into_iter()
                    .enumerate()
                    .map(|(candidate, (source, dated))| {
                        let total = ranks.iter().map(|ranks| ranks[candidate]).sum::<usize>();
                        let mean = time_weighted(dated.iter().flat_map(|(_, _, day)| day.iter().copied()), wind);
                        (source, total, mean.zip(long_term).map_or_default(|(own, mean)| (own - mean).abs()), dated)
                    })
                    .sorted_by_key(|&(_, total, ..)| total)
                    .take(CANDIDATES)
                    .min_by(|(left_year, left_rank, left, _), (right_year, right_rank, right, _)| left.total_cmp(right).then(left_rank.cmp(right_rank)).then(left_year.cmp(right_year)))
                    .map(|(_, _, _, dated)| dated)
                    .ok_or(Refusal::Typical(month))
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()?;
        let leap = civil::Date::new(year, 1, 1)?.in_leap_year();
        let records = chosen
            .into_iter()
            .flatten()
            .filter(|(date, ..)| leap || (date.month(), date.day()) != (2, 29))
            .flat_map(|(_, _, day)| day.iter().copied())
            .map(|hour| redated(hour.clone(), zone(self), year))
            .collect::<Result<Vec<_>, _>>()?;
        let typical = Self::try_new(self.site.clone(), records)?;
        let dated = typical.records.iter().map(|hour| (local(&typical, hour).date(), hour)).chunk_by(|&(date, _)| date);
        let daily = (&dated).into_iter().filter_map(|(date, day)| time_weighted(day.map(|(_, hour)| hour), dry_bulb).map(|mean| (date, mean))).collect_vec();
        let southern = self.site.as_ref().position.latitude().is_sign_negative();
        let seasons = [("Winter", [12, 1, 2], Some(("Min", -1.0))), ("Spring", [3, 4, 5], None), ("Summer", [6, 7, 8], Some(("Max", 1.0))), ("Autumn", [9, 10, 11], None)];
        let periods = seasons
            .into_iter()
            .flat_map(|(season, quarter, extreme): (&str, [i8; 3], Option<(&str, f64)>)| {
                let months = quarter.map(|month| ((month - 1) + 6 * i8::from(southern)).rem_euclid(12) + 1);
                let means = daily.iter().copied().filter(|(date, _)| months.contains(&date.month())).collect_vec();
                let average = weighted(means.iter().map(|&(_, mean)| (mean, 1.0)));
                let weeks = means
                    .array_windows::<WEEK>()
                    .filter(|week| week.array_windows().all(|&[(earlier, _), (later, _)]| earlier.tomorrow().ok() == Some(later)))
                    .map(|week @ &[(first, _), .., (last, _)]| (first, last, week.iter().map(|&(_, mean)| mean).mean()))
                    .collect_vec();
                let period = |name: String, kind: Kind, (first, last, _): (civil::Date, civil::Date, f64)| Period {
                    name,
                    kind,
                    days: RangeInclusive { start: Day::Date { month: first.month(), day: first.day() }, last: Day::Date { month: last.month(), day: last.day() } },
                };
                let nearest = |target: f64| weeks.iter().copied().min_by(|(_, _, left), (_, _, right)| (left - target).abs().total_cmp(&(right - target).abs()));
                let typical_week = average.and_then(nearest).map(|week| period(format!("{season} - Week Nearest Average Temperature For Period"), Kind::Typical, week));
                let extreme_week = extreme.and_then(|(bound, sign)| {
                    weeks
                        .iter()
                        .map(|&(_, _, mean)| mean)
                        .max_by(|left, right| (sign * left).total_cmp(&(sign * right)))
                        .and_then(nearest)
                        .map(|week| period(format!("{season} - Week Nearest {bound} Temperature For Period"), Kind::Extreme, week))
                });
                iter::chain(extreme_week, typical_week)
            })
            .collect();
        Ok((typical, periods))
    }

    // --- [WIND]

    pub fn rose<K>(&self, key: impl Fn(civil::DateTime, &Hour) -> Option<K>, sectors: NonZero<u16>, edges: &[Velocity]) -> Result<BTreeMap<K, Rose>, WeatherError>
    where K: Ord + Hash {
        let rising = !edges.is_empty() && edges.iter().copied().all(positive) && edges.is_sorted_by(|lower, upper| lower < upper);
        let count = NonZero::<usize>::from(sectors);
        refused((!rising).then_some(Refusal::Edges))?;
        Ok(self
            .records
            .iter()
            .filter_map(|hour| {
                let speed = hour.wind_speed?;
                let cell = match (edges.partition_point(|&edge| edge <= speed).checked_sub(1), hour.wind_direction) {
                    (None, _) => Some(None),
                    (Some(bin), Some(direction)) => Some(Some((sector(direction, count), bin))),
                    (Some(_), None) => None,
                }?;
                key(local(self, hour), hour).map(|group| (group, (cell, Time::new::<second>(length(hour.interval).as_secs_f64()))))
            })
            .into_group_map()
            .into_iter()
            .map(|(group, cells)| {
                let (calm, binned): (Vec<_>, Vec<_>) = cells.into_iter().partition_map(|(cell, time)| cell.map_or(Either::Left(time), |cell| Either::Right((cell, time))));
                let totals = binned.into_iter().into_grouping_map().sum();
                (group, Rose { calm: calm.into_iter().sum(), frequency: Array2::from_shape_fn((count.get(), edges.len()), |cell| totals.get(&cell).copied().unwrap_or_default()) })
            })
            .collect())
    }

    // --- [READINGS]

    fn readings<K, D>(
        &self,
        key: impl Fn(civil::DateTime, &Hour) -> Option<K>,
        field: impl Fn(&Hour) -> Option<Quantity<D, SI<f64>, f64>>,
        absent: impl Fn(usize) -> Option<Refusal>,
    ) -> impl Iterator<Item = Validated<(K, (f64, f64)), Refusal>>
    where
        D: si::Dimension + ?Sized,
    {
        self.records.iter().enumerate().filter_map(move |(index, hour)| {
            let group = key(local(self, hour), hour)?;
            match field(hour) {
                Some(quantity) if quantity.is_finite() => Some(Validated::Good((group, (quantity.value, length(hour.interval).as_secs_f64())))),
                Some(_) => Some(Validated::fail(Refusal::Hour { index, defect: HourDefect::NonFinite })),
                None => absent(index).map(Validated::fail),
            }
        })
    }

    fn daily<K, T>(&self, key: impl Fn(civil::Date) -> Option<K>, reduce: impl Fn(Vec<(f64, f64)>) -> Option<T>) -> Result<Vec<(K, T)>, WeatherError> {
        Ok(grouped(self.readings(|at, _| key(at.date()).map(|_| at.date()), |hour| hour.dry_bulb, |index| Some(Refusal::Hour { index, defect: HourDefect::Incomplete })), Some)?
            .into_iter()
            .filter_map(|(date, day)| key(date).zip(reduce(day)))
            .collect())
    }
}

pub fn wind(speed: Velocity, anemometer: Length, height: Length, profile: Profile) -> Result<Velocity, WeatherError> {
    match profile {
        Profile::Power { site, station } => {
            let coefficients = [site, station].map(|terrain| match terrain {
                Terrain::Country => (0.14, Length::new::<meter>(270.0)),
                Terrain::Suburbs => (0.22, Length::new::<meter>(370.0)),
                Terrain::City => (0.33, Length::new::<meter>(460.0)),
                Terrain::Ocean => (0.10, Length::new::<meter>(210.0)),
                Terrain::Stated { exponent, thickness } => (exponent, thickness),
            });
            refused(
                iter::chain((!(speed.is_finite() && speed.value >= 0.0)).then_some(Refusal::Speed(speed)), [anemometer, height].into_iter().filter(|&length| !positive(length)).map(Refusal::Height))
                    .chain(
                        coefficients
                            .into_iter()
                            .filter(|&(exponent, thickness)| !((0.0..=1.0).contains(&exponent) && positive(thickness)))
                            .map(|(exponent, thickness)| Refusal::Terrain { exponent, thickness }),
                    ),
            )?;
            let [(site_exponent, site_thickness), (station_exponent, station_thickness)] = coefficients;
            Ok(speed * ((station_thickness / anemometer).get::<ratio>().max(1.0).powf(station_exponent) * (height / site_thickness).get::<ratio>().min(1.0).powf(site_exponent)))
        }
        Profile::Logarithmic { roughness, displacement } => {
            refused(
                iter::chain((!speed.is_finite()).then_some(Refusal::Speed(speed)), [anemometer, height].into_iter().filter(|length| !length.is_finite()).map(Refusal::Height))
                    .chain((!(roughness.is_finite() && displacement.is_finite())).then_some(Refusal::Logarithmic { roughness, displacement })),
            )?;
            let converted = |length: Length| thermalcomfort::Length::from_meters(length.get::<meter>());
            let options = ScaleWindSpeedLogOptions { z1: converted(anemometer), z0: converted(roughness), d: converted(displacement), round_output: false };
            Ok(Velocity::new::<meter_per_second>(scale_wind_speed_log(Speed::from_meters_per_second(speed.get::<meter_per_second>()), converted(height), options)?.as_meters_per_second()))
        }
    }
}

fn grouped<K, T>(readings: impl IntoIterator<Item = Validated<(K, (f64, f64)), Refusal>>, finish: impl Fn(Vec<(f64, f64)>) -> Option<T>) -> Result<BTreeMap<K, T>, WeatherError>
where K: Ord + Hash {
    Ok(readings.into_iter().collect::<Validated<Vec<_>, _>>().ok()?.into_iter().into_group_map().into_iter().filter_map(|(key, readings)| finish(readings).map(|value| (key, value))).collect())
}
