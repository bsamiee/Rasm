use core::cmp::Ordering;
use core::iter;
use core::range::Range;

use itertools::Itertools as _;
use jiff::{SignedDuration, Span, Timestamp};
use nalgebra::Vector2;
use uom::si::f64::{Length, Ratio, Time};
use uom::si::length::meter;
use uom::si::ratio::ratio;
use uom::si::time::second;
use uom::si::{self, Quantity, SI};

use crate::{Hour, Hours, Refusal, WeatherError, bearing, heading, measure, refused};

impl<S: Clone> Hours<S> {
    pub fn resampled(&self, step: SignedDuration, gap: SignedDuration) -> Result<Self, WeatherError> {
        fn received<D>(
            run: &[Hour],
            gap: SignedDuration,
            field: impl Fn(&Hour) -> Option<Quantity<D, SI<f64>, f64>> + Copy,
        ) -> impl FnMut(Range<Timestamp>, Ordering) -> Option<Quantity<D, SI<f64>, f64>>
        where
            D: si::Dimension + ?Sized,
        {
            let mut midpoint = instant(run, |hour| hour.interval.start.as_nanosecond() + hour.interval.end.as_nanosecond(), gap, field);
            let value = move |hour: &Hour| field(hour).map(|quantity| quantity.value);
            move |interval, resolution| match resolution {
                Ordering::Less => midpoint(interval.start.as_nanosecond() + interval.end.as_nanosecond()),
                Ordering::Equal | Ordering::Greater => averaged(run, interval, |hour| hour.interval, gap, value).map(measure),
            }
        }

        macro_rules! resample {
        ($run:ident, $intervals:expr; $($point:ident),*; $($flux:ident),*) => {{
            let ending = |hour: &Hour| hour.interval.end.as_nanosecond() * 2;
            $(let mut $point = instant($run, ending, gap, |hour| hour.$point);)*
            $(let mut $flux = received($run, gap, |hour| hour.$flux);)*
            let toward = |component: fn(Vector2<f64>) -> f64| instant($run, ending, gap, move |hour| hour.wind_direction.map(|direction| Ratio::new::<ratio>(component(heading(direction)))));
            let (mut east, mut north) = (toward(|vector| vector.x), toward(|vector| vector.y));
            $intervals.map(move |[start, end]| {
                let interval = Range { start, end };
                let to = end.as_nanosecond() * 2;
                let span = Time::new::<second>(length(interval).as_secs_f64());
                let holding = &$run[$run.partition_point(|hour| hour.interval.end < end)];
                let resolution = length(interval).cmp(&length($run[$run.partition_point(|hour| hour.interval.end <= start)].interval));
                let precipitation = averaged($run, interval, |hour| hour.interval, gap, |hour| hour.precipitation.map(|depth| depth.value / length(hour.interval).as_secs_f64()))
                    .map(|rate| Length::new::<meter>(rate * span.value));
                Hour {
                    interval,
                    flags: holding.flags.clone(),
                    $($point: $point(to),)*
                    $($flux: $flux(interval, resolution),)*
                    wind_direction: east(to).zip(north(to)).map(|(east, north)| bearing(Vector2::new(east.get::<ratio>(), north.get::<ratio>()))),
                    ceiling: holding.ceiling,
                    present_weather: holding.present_weather,
                    precipitation,
                    precipitation_period: precipitation.map(|_| span),
                }
            })
        }};
        }
        let period = Span::try_from(step)?;
        refused(runs(&self.records).filter_map(|(_, interval)| (!(step.is_positive() && aligned(length(interval), step))).then_some(Refusal::Resolution { start: interval.start, step })))?;
        let records = runs(&self.records)
            .flat_map(|(run, interval)| {
                resample!(run, interval.start.series(period).take_while(move |&at| at < interval.end).chain([interval.end]).array_windows::<2>();
                    dry_bulb, dew_point, relative_humidity, pressure, wind_speed, total_sky_cover, opaque_sky_cover, visibility,
                    precipitable_water, aerosol_optical_depth, snow_depth, since_snowfall, albedo;
                    extraterrestrial_horizontal, extraterrestrial_normal, infrared, global_irradiance, direct_irradiance, diffuse_irradiance, global_illuminance, direct_illuminance,
                    diffuse_illuminance, zenith_luminance
                )
            })
            .collect();
        Ok(Self { site: self.site.clone(), records })
    }
}

fn instant<D>(run: &[Hour], node: impl Fn(&Hour) -> i128, gap: SignedDuration, field: impl Fn(&Hour) -> Option<Quantity<D, SI<f64>, f64>>) -> impl FnMut(i128) -> Option<Quantity<D, SI<f64>, f64>>
where D: si::Dimension + ?Sized {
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
                measure((later.value - earlier.value).mul_add(share, earlier.value))
            }),
            [Some((index, time, value)), None] => (index + 1 == run.len() || near(time)).then_some(value),
            [None, Some((index, time, value))] => (index == 0 || near(time)).then_some(value),
        }
    }
}

pub(crate) fn averaged<T>(items: &[T], interval: Range<Timestamp>, span: impl Fn(&T) -> Range<Timestamp>, gap: SignedDuration, value: impl Fn(&T) -> Option<f64>) -> Option<f64> {
    let first = items.partition_point(|item| span(item).end <= interval.start);
    let (sum, covered) = items
        .iter()
        .skip(first)
        .map_while(|item| {
            let part = span(item);
            (part.start < interval.end).then(|| (item, Range { start: part.start.max(interval.start), end: part.end.min(interval.end) }))
        })
        .filter_map(|(item, part)| value(item).map(|value| (value, length(part))))
        .fold((0.0, SignedDuration::ZERO), |(sum, covered), (value, weight)| (weight.as_secs_f64().mul_add(value, sum), covered + weight));
    (covered.is_positive() && length(interval) - covered <= gap).then_some(sum / covered.as_secs_f64())
}

pub(crate) fn weighted(readings: impl IntoIterator<Item = (f64, f64)>) -> Option<f64> {
    let (sum, total) = readings.into_iter().fold((0.0, 0.0), |(sum, total), (value, weight)| (weight.mul_add(value, sum), total + weight));
    (total > 0.0).then_some(sum / total)
}

pub(crate) fn quantile(count: u64, share: f64, at: impl Fn(u64) -> f64) -> Option<f64> {
    (count > 0 && (0.0..=1.0).contains(&share)).then(|| {
        let rank = (count as f64 + 1.0 / 3.0).mul_add(share, 1.0 / 3.0).clamp(1.0, count as f64);
        let index = rank.to_int_saturating::<u64>() - 1;
        let fraction = rank.fract();
        let lower = at(index);
        match index + 1 {
            next if next < count && fraction > 0.0 => at(next).mul_add(fraction, lower * (1.0 - fraction)),
            _ => lower,
        }
    })
}

pub(crate) fn runs(records: &[Hour]) -> impl Iterator<Item = (&[Hour], Range<Timestamp>)> {
    records.chunk_by(|earlier, later| earlier.interval.end == later.interval.start).map(|run| (run, Range { start: run[0].interval.start, end: run[run.len() - 1].interval.end }))
}

pub(crate) fn aligned(duration: SignedDuration, step: SignedDuration) -> bool { duration.as_nanos().checked_rem_euclid(step.as_nanos()) == Some(0) }

pub(crate) fn length(interval: Range<Timestamp>) -> SignedDuration { interval.end.duration_since(interval.start) }
