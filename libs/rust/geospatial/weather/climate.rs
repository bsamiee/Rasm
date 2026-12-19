use core::hash::Hash;
use core::iter;
use core::num::NonZero;
use core::ops::Mul;
use core::range::{Range, RangeInclusive};
use std::collections::BTreeMap;

use itertools::Itertools as _;
use jiff::tz::TimeZone;
use jiff::{Span, Timestamp, civil};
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

use crate::comfort::quantity;
use crate::epw::{Day, Kind, Period};
use crate::errors::refused;
use crate::series::{WeightedMean, length, local, measure, positive, quantile, redated, weighted, zone};
use crate::{Hour, HourDefect, Hours, Refusal, WeatherError};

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
        let mut defects = Vec::new();
        let readings = self.records.iter().enumerate().filter_map(|(index, hour)| {
            let group = key(local(self, hour), hour)?;
            let quantity = field(hour)?;
            match quantity {
                finite if finite.is_finite() => Some((group, WeightedMean { value: finite.value, time: length(hour.interval).as_secs_f64() })),
                _ => {
                    defects.push(Refusal::Hour { index, defect: HourDefect::NonFinite });
                    None
                }
            }
        });
        let summaries = match statistic {
            Statistic::Mean => readings.into_grouping_map().reduce(|mean, _, value| mean.merge(value)).into_iter().map(|(group, mean)| (group, measure(mean.value))).collect(),
            Statistic::Sum => readings.map(|(group, reading)| (group, reading.value)).into_grouping_map().sum().into_iter().map(|(group, total)| (group, measure(total))).collect(),
            Statistic::Quantile(tau) => readings.into_group_map().into_iter().filter_map(|(group, readings)| percentile(readings, tau).map(|value| (group, measure(value)))).collect(),
        };
        refused(defects)?;
        Ok(summaries)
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
        let days = match method {
            DegreeDayMethod::MeanTemperature =>
                self.daily(key, |prior, value| prior.map_or(value, |mean: WeightedMean| mean.merge(value)))?.into_iter().map(|(group, reading)| (group, excess(reading.value, reading.time))).collect(),
            DegreeDayMethod::Integration => self.daily(key, |prior, reading| prior.unwrap_or_default() + excess(reading.value, reading.time))?,
        };
        Ok(days.into_iter().into_grouping_map().sum().into_iter().collect())
    }

    pub fn running_mean(&self, days: NonZero<usize>, options: RunningMeanOutdoorTemperatureOptions) -> Result<Vec<(civil::Date, ThermodynamicTemperature)>, WeatherError> {
        refused((!(0.0..=1.0).contains(&options.alpha)).then_some(Refusal::Alpha(options.alpha)))?;
        Ok(self
            .daily(Some, |prior, value| prior.map_or(value, |mean: WeightedMean| mean.merge(value)))?
            .chunk_by(|(earlier, _), (later, _)| earlier.tomorrow().is_ok_and(|next| next == *later))
            .flat_map(|run| {
                let recent = run.iter().rev().map(|&(_, mean)| Temperature::from_kelvin(mean.value)).collect_vec();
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
        fn daily_means<const N: usize>(day: &[&Hour], fields: [fn(&Hour) -> Option<f64>; N]) -> [Option<f64>; N] {
            day.iter()
                .fold([None::<WeightedMean>; N], |averages, hour| {
                    let time = length(hour.interval).as_secs_f64();
                    core::array::from_fn(|index| match (averages[index], fields[index](hour)) {
                        (earlier, None) => earlier,
                        (None, Some(value)) => Some(WeightedMean { value, time }),
                        (Some(earlier), Some(value)) => Some(earlier.merge(WeightedMean { value, time })),
                    })
                })
                .map(|mean| mean.map(|mean| mean.value))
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
                            ((index + 1) as f64 / count - expected).abs() / (count - 1.0)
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
            .map(|(date, day)| (date, daily_means(&day, parameters), day))
            .sorted_by_key(|&(date, ..)| date)
            .into_group_map_by(|(date, ..)| date.month());
        let chosen = (1..=12_i8)
            .map(|month| {
                let dates = calendar.get(&month).ok_or(Refusal::Typical(month))?;
                let years = dates.iter().into_group_map_by(|(date, ..)| date.year()).into_iter().sorted_by_key(|&(source, _)| source).collect_vec();
                let rank = core::array::from_fn::<_, 3, _>(|parameter| ranks(dates, &years, |(_, means, _)| means[parameter]));
                let long_term = time_weighted(dates.iter().flat_map(|(_, _, day)| day.iter().copied()), wind);
                years
                    .into_iter()
                    .enumerate()
                    .map(|(candidate, (source, dated))| {
                        let total = rank.iter().map(|ranks| ranks[candidate]).sum::<usize>();
                        let mean = time_weighted(dated.iter().flat_map(|(_, _, day)| day.iter().copied()), wind);
                        (source, total, mean.zip(long_term).map_or(f64::INFINITY, |(own, mean)| (own - mean).abs()), dated)
                    })
                    .k_smallest_by_key(CANDIDATES, |&(source, total, ..)| (total, source))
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
            .map(|hour| Ok::<_, jiff::Error>(Hour { interval: redated(hour.interval, zone(self), year)?, ..hour.clone() }))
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
                    .map(|week @ &[(first, _), .., (last, _)]| (first, last, week.iter().map(|&(_, mean)| mean).mean()));
                let period = |name: String, kind: Kind, (first, last, _): (civil::Date, civil::Date, f64)| Period {
                    name,
                    kind,
                    days: RangeInclusive { start: Day::Date { month: first.month(), day: first.day() }, last: Day::Date { month: last.month(), day: last.day() } },
                };
                let nearest = |target: f64| weeks.clone().min_by(|(_, _, left), (_, _, right)| (left - target).abs().total_cmp(&(right - target).abs()));
                let typical_week = average.and_then(nearest).map(|week| period(format!("{season} - Week Nearest Average Temperature For Period"), Kind::Typical, week));
                let extreme_week = extreme.and_then(|(bound, sign)| {
                    weeks
                        .min_by(|(_, _, left), (_, _, right)| (sign * right).total_cmp(&(sign * left)))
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
            .into_grouping_map()
            .fold_with(
                |_, _| Rose { calm: Time::default(), frequency: Array2::default((count.get(), edges.len())) },
                |mut rose, _, (cell, time)| {
                    match cell {
                        Some(cell) => rose.frequency[cell] += time,
                        None => rose.calm += time,
                    }
                    rose
                },
            )
            .into_iter()
            .collect())
    }

    // --- [READINGS]

    fn daily<K, T>(&self, key: impl Fn(civil::Date) -> Option<K>, add: impl Fn(Option<T>, WeightedMean) -> T) -> Result<Vec<(K, T)>, WeatherError> {
        fn parts(zone: &TimeZone, interval: Range<Timestamp>) -> impl Iterator<Item = (civil::Date, f64)> {
            let day = Span::new().days(1);
            let transitions = zone.following(interval.start).map(|change| change.timestamp()).take_while(move |&at| at < interval.end);
            iter::chain([interval.start], transitions).chain([interval.end]).array_windows::<2>().flat_map(move |[start, end]| {
                let offset = zone.to_offset(start);
                let [first, last] = [start, end].map(|at| offset.to_datetime(at));
                first.date().series(day).take_while(move |&date| date <= last.date()).filter_map(move |date| {
                    let covered_start = civil::DateTime::from(date).max(first);
                    let covered_end = match date {
                        date if date < last.date() => civil::DateTime::from(date + day),
                        _ => last,
                    };
                    let duration = covered_end.duration_since(covered_start);
                    duration.is_positive().then_some((date, duration.as_secs_f64()))
                })
            })
        }
        let zone = zone(self);
        let mut days = BTreeMap::new();
        let mut missing = Vec::new();
        self.records.iter().enumerate().flat_map(|(index, hour)| parts(zone, hour.interval).map(move |(date, elapsed)| (date, elapsed, index, hour.dry_bulb))).for_each(
            |(date, elapsed, index, temperature)| {
                let day = days.entry(date).or_insert_with(|| key(date).map(|group| (group, None)));
                day.as_mut().into_iter().for_each(|(_, readings)| match temperature {
                    Some(temperature) => *readings = Some(add(readings.take(), WeightedMean { value: temperature.value, time: elapsed })),
                    None => missing.push(Refusal::Hour { index, defect: HourDefect::Incomplete }),
                });
            },
        );
        missing.dedup();
        refused(missing)?;
        Ok(days.into_values().flatten().filter_map(|(group, reading)| reading.map(|value| (group, value))).collect())
    }
}

fn percentile(readings: Vec<WeightedMean>, tau: Ratio) -> Option<f64> {
    fn at(readings: &mut [(f64, u64)], rank: u64) -> f64 {
        let (lower, (pivot, weight), upper) = readings.select_nth_unstable_by(readings.len() / 2, |(left, _), (right, _)| left.total_cmp(right));
        let below = lower.iter().map(|&(_, lower_weight)| lower_weight).fold(0, u64::saturating_add);
        match rank.checked_sub(below) {
            None => at(lower, rank),
            Some(rank) if rank < *weight => *pivot,
            Some(rank) => at(upper, rank - *weight),
        }
    }

    let step = readings.iter().map(|reading| reading.time).reduce(f64::min)?;
    let mut weights = readings.into_iter().map(|reading| (reading.value, (reading.time / step).round().max(1.0).to_int_saturating::<u64>())).collect_vec();
    let count = weights.iter().map(|&(_, weight)| weight).fold(0, u64::saturating_add);
    quantile(count, tau.get::<ratio>(), |index| at(&mut weights, index))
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
