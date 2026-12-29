use core::cmp::Ordering;
use core::iter;
use core::marker::PhantomData;
use core::range::Range;

use itertools::Itertools as _;
use jiff::tz::TimeZone;
use jiff::{SignedDuration, Timestamp, civil};
use nalgebra::Vector2;
use rasm_site::solar::{Refraction, Sun};
use rasm_site::{Place, SiteError};
use uom::si::angle::radian;
use uom::si::f64::{Angle, HeatFluxDensity, Illuminance, Length, Luminance, Pressure, Ratio, ThermodynamicTemperature, Time, Velocity};
use uom::si::time::second;
use uom::si::{self, Quantity, SI};

use crate::errors::refused;
use crate::{HourDefect, Refusal, WeatherError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Ceiling {
    Height(Length),
    Unlimited,
    Cirroform,
}

macro_rules! measurements {
    (point { $($point:ident: $point_type:ty,)+ } flux { $($flux:ident: $flux_type:ty,)+ }) => {
        #[derive(Debug, Clone, PartialEq)]
        pub struct Hour {
            pub interval: Range<Timestamp>,
            pub flags: Option<String> = None,
            $(pub $point: Option<$point_type> = None,)+
            $(pub $flux: Option<$flux_type> = None,)+
            pub wind_direction: Option<Angle> = None,
            pub ceiling: Option<Ceiling> = None,
            pub present_weather: Option<[u8; 9]> = None,
            pub precipitation: Option<Length> = None,
            pub precipitation_period: Option<Time> = None,
        }

        impl Hour {
            fn finite(&self) -> bool {
                let height = match self.ceiling {
                    Some(Ceiling::Height(height)) => Some(height.value),
                    None | Some(Ceiling::Unlimited | Ceiling::Cirroform) => None,
                };
                [$(self.$point.map(|value| value.value),)+ $(self.$flux.map(|value| value.value),)+ self.wind_direction.map(|angle| angle.value),
                    self.precipitation.map(|depth| depth.value), self.precipitation_period.map(|period| period.value), height]
                    .into_iter().flatten().all(f64::is_finite)
            }

            fn sampler(run: &[Self], gap: SignedDuration) -> impl FnMut(Range<Timestamp>, &[Self]) -> Self {
                let ending = |hour: &Self| hour.interval.end.as_nanosecond() * 2;
                let middle = |interval: Range<Timestamp>| interval.start.as_nanosecond() + interval.end.as_nanosecond();
                $(let mut $point = instant(run, ending, gap, |hour| hour.$point, blend_quantity);)+
                $(let mut $flux = instant(run, move |hour| middle(hour.interval), gap, |hour| hour.$flux, blend_quantity);)+
                let mut direction = instant(run, ending, gap, |hour| hour.wind_direction.map(heading), |first, last, share| first.zip_map(&last, |left, right| blend(left, right, share)));
                move |interval: Range<Timestamp>, overlap: &[Self]| {
                    let to = interval.end.as_nanosecond() * 2;
                    let holding = &overlap[overlap.len() - 1];
                    let resolution = length(interval).cmp(&length(overlap[0].interval));
                    let precipitation = precipitation(overlap, interval, gap);
                    Self {
                        interval,
                        flags: holding.flags.clone(),
                        $($point: $point(to),)+
                        $($flux: match resolution {
                            Ordering::Less => $flux(middle(interval)),
                            Ordering::Equal | Ordering::Greater => averaged(overlap, interval, gap, |hour| hour.$flux.map(|value| value.value)).map(measure),
                        },)+
                        wind_direction: direction(to).map(bearing),
                        ceiling: holding.ceiling,
                        present_weather: holding.present_weather,
                        precipitation,
                        precipitation_period: precipitation.map(|_| Time::new::<second>(length(interval).as_secs_f64())),
                    }
                }
            }
        }
    };
}

measurements! {
    point {
        dry_bulb: ThermodynamicTemperature, dew_point: ThermodynamicTemperature, relative_humidity: Ratio, pressure: Pressure,
        wind_speed: Velocity, total_sky_cover: Ratio, opaque_sky_cover: Ratio, visibility: Length,
        precipitable_water: Length, aerosol_optical_depth: Ratio, snow_depth: Length, since_snowfall: Time, albedo: Ratio,
    }
    flux {
        extraterrestrial_horizontal: HeatFluxDensity, extraterrestrial_normal: HeatFluxDensity, infrared: HeatFluxDensity,
        global_irradiance: HeatFluxDensity, direct_irradiance: HeatFluxDensity, diffuse_irradiance: HeatFluxDensity,
        global_illuminance: Illuminance, direct_illuminance: Illuminance, diffuse_illuminance: Illuminance, zenith_luminance: Luminance,
    }
}

#[derive(Debug, Clone, PartialEq, derive_more::AsRef, derive_more::Into)]
pub struct Hours<S = Place> {
    #[as_ref]
    pub(crate) site: S,
    #[as_ref([Hour])]
    pub(crate) records: Vec<Hour>,
}

impl<S> Hours<S> {
    pub fn try_new(site: S, hours: Vec<Hour>) -> Result<Self, WeatherError> {
        refused(
            hours
                .iter()
                .enumerate()
                .flat_map(|(index, hour)| {
                    [
                        (hour.interval.is_empty() || hours[..index].last().is_some_and(|before| hour.interval.start < before.interval.end))
                            .then_some(Refusal::Hour { index, defect: HourDefect::Interval }),
                        (!hour.finite()).then_some(Refusal::Hour { index, defect: HourDefect::NonFinite }),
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

impl<S: Clone> Hours<S> {
    pub fn resampled(&self, step: SignedDuration, gap: SignedDuration) -> Result<Self, WeatherError> {
        refused(runs(&self.records).filter_map(|(_, interval)| (!(step.is_positive() && aligned(length(interval), step))).then_some(Refusal::Resolution { start: interval.start, step })))?;
        let records = runs(&self.records)
            .flat_map(|(run, interval)| {
                let mut sample = Hour::sampler(run, gap);
                let boundaries = iter::successors(Some(interval.start), move |&at| (at < interval.end).then(|| at + step));
                boundaries.array_windows().scan([0, 0], move |cursor, [start, end]| {
                    let [first, through] = *cursor;
                    let first = first + run[first..].iter().take_while(|hour| hour.interval.end <= start).count();
                    let through = through + run[through..].iter().take_while(|hour| hour.interval.start < end).count();
                    *cursor = [first, through];
                    Some(sample(Range { start, end }, &run[first..through]))
                })
            })
            .collect();
        Self::try_new(self.site.clone(), records)
    }
}

#[derive(Clone, Copy)]
pub(crate) struct WeightedMean {
    pub(super) value: f64,
    pub(super) time: f64,
}

impl WeightedMean {
    pub(super) fn merge(self, later: Self) -> Self {
        let time = self.time + later.time;
        Self { value: blend(self.value, later.value, later.time / time), time }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RESAMPLING]

fn instant<T>(run: &[Hour], node: impl Fn(&Hour) -> i128, gap: SignedDuration, field: impl Fn(&Hour) -> Option<T>, interpolate: impl Fn(T, T, f64) -> T) -> impl FnMut(i128) -> Option<T>
where T: Copy {
    let samples = run.iter().enumerate().filter_map(move |(index, hour)| field(hour).map(|quantity| (index, node(hour), quantity)));
    let mut brackets = iter::once(None).chain(samples.map(Some)).chain([None]).array_windows().peekable();
    let gap = gap.as_nanos() * 2;
    move |at| {
        _ = brackets.peeking_take_while(|&[_, next]| next.is_some_and(|(_, time, _)| time < at)).last();
        let near = |time: i128| (time - at).abs() <= gap;
        match brackets.peek().copied()? {
            [None, None] => None,
            [_, Some((_, time, later))] if time <= at => Some(later),
            [Some((before, earlier_time, earlier)), Some((after, later_time, later))] => (after == before + 1 || later_time - earlier_time <= gap).then(|| {
                let share = (at - earlier_time) as f64 / (later_time - earlier_time) as f64;
                interpolate(earlier, later, share)
            }),
            [Some((index, time, value)), None] => (index + 1 == run.len() || near(time)).then_some(value),
            [None, Some((index, time, value))] => (index == 0 || near(time)).then_some(value),
        }
    }
}

fn averaged(items: &[Hour], interval: Range<Timestamp>, gap: SignedDuration, field: impl Fn(&Hour) -> Option<f64>) -> Option<f64> {
    let samples = items.iter().filter_map(|hour| field(hour).map(|value| (value, overlap_length(hour, interval))));
    let (mean, covered) = samples.reduce(|(mean, covered), (value, weight)| {
        let total = covered + weight;
        (blend(mean, value, weight.as_secs_f64() / total.as_secs_f64()), total)
    })?;
    (length(interval) - covered <= gap).then_some(mean)
}

fn overlap_length(hour: &Hour, interval: Range<Timestamp>) -> SignedDuration { hour.interval.end.min(interval.end).duration_since(hour.interval.start.max(interval.start)) }

fn precipitation(items: &[Hour], interval: Range<Timestamp>, gap: SignedDuration) -> Option<Length> {
    let (depth, wet) = items
        .iter()
        .filter_map(|hour| {
            let covered = overlap_length(hour, interval);
            hour.precipitation.map(|depth| (depth * (covered.as_secs_f64() / length(hour.interval).as_secs_f64()), covered))
        })
        .fold((Length::default(), SignedDuration::ZERO), |(depth, wet), (part, covered)| (depth + part, wet + covered));
    (wet.is_positive() && length(interval) - wet <= gap).then(|| depth * (length(interval).as_secs_f64() / wet.as_secs_f64()))
}

fn blend_quantity<D>(first: Quantity<D, SI<f64>, f64>, last: Quantity<D, SI<f64>, f64>, share: f64) -> Quantity<D, SI<f64>, f64>
where D: si::Dimension + ?Sized {
    measure(blend(first.value, last.value, share))
}

fn blend(first: f64, last: f64, fraction: f64) -> f64 {
    match last - first {
        delta if delta.is_finite() => delta.mul_add(fraction, first),
        _ => last.mul_add(fraction, first * (1.0 - fraction)),
    }
}

// --- [STATISTICS]

pub(crate) fn weighted(readings: impl IntoIterator<Item = (f64, f64)>) -> Option<f64> {
    readings.into_iter().filter(|&(_, weight)| weight > 0.0).map(|(value, time)| WeightedMean { value, time }).reduce(WeightedMean::merge).map(|mean| mean.value)
}

pub(crate) fn quantile(count: u64, share: f64, mut at: impl FnMut(u64) -> f64) -> Option<f64> {
    (count > 0 && (0.0..=1.0).contains(&share)).then(|| {
        let rank = (count as f64 + 1.0 / 3.0).mul_add(share, 1.0 / 3.0).clamp(1.0, count as f64);
        let index = rank.to_int_saturating::<u64>() - 1;
        let fraction = rank.fract();
        let lower = at(index);
        match index + 1 {
            next if next < count && fraction > 0.0 => blend(lower, at(next), fraction),
            _ => lower,
        }
    })
}

// --- [TIME]

pub(crate) fn aligned(duration: SignedDuration, step: SignedDuration) -> bool { duration.as_nanos().checked_rem_euclid(step.as_nanos()) == Some(0) }

pub(crate) fn runs(records: &[Hour]) -> impl Iterator<Item = (&[Hour], Range<Timestamp>)> {
    records.chunk_by(|earlier, later| earlier.interval.end == later.interval.start).map(|run| (run, Range { start: run[0].interval.start, end: run[run.len() - 1].interval.end }))
}

pub(crate) fn length(interval: Range<Timestamp>) -> SignedDuration { interval.end.duration_since(interval.start) }

pub(crate) fn local<S>(hours: &Hours<S>, hour: &Hour) -> civil::DateTime
where S: AsRef<Place> {
    hours.site.as_ref().zone.to_datetime(hour.interval.start)
}

pub(crate) fn redated(interval: Range<Timestamp>, zone: &TimeZone, year: i16) -> Result<Range<Timestamp>, jiff::Error> {
    let start = zone.to_timestamp(zone.to_datetime(interval.start).with().year(year).build()?)?;
    Ok(Range { start, end: start.checked_add(length(interval))? })
}

// --- [MEASUREMENTS]

pub(crate) fn heading(direction: Angle) -> Vector2<f64> {
    let (east, north) = direction.get::<radian>().sin_cos();
    Vector2::new(east, north)
}

pub(crate) fn bearing(toward: Vector2<f64>) -> Angle { Angle::new::<radian>(toward.x.atan2(toward.y).rem_euclid(Angle::FULL_TURN.get::<radian>())) }

pub(crate) const fn measure<D>(value: f64) -> Quantity<D, SI<f64>, f64>
where D: si::Dimension + ?Sized {
    Quantity { dimension: PhantomData, units: PhantomData, value }
}

pub(crate) fn positive<D>(quantity: Quantity<D, SI<f64>, f64>) -> bool
where D: si::Dimension + ?Sized {
    quantity.value.is_normal() && quantity.value.is_sign_positive()
}
