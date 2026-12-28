use core::hash::{BuildHasher, Hash};
use core::iter;
use std::error::Report;

use indexmap::IndexSet;
use itertools::Itertools as _;
use jiff::Timestamp;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use typst::foundations::Decimal;
use zink_d3::scale::{Band, Continuous, Point, Ticks as _, Transform};
use zink_d3::{ticks, time};

use super::Scale;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn fraction(offset: f64, span: f64) -> Option<f64> {
    let ratio = match (offset, span) {
        (0.0, 0.0) => 0.5,
        _ => offset / span,
    };
    ratio.is_finite().then_some(ratio)
}

fn positions<T>(domain: [T; 2], values: Vec<T>) -> Vec<T>
where T: PartialEq {
    match values.len() {
        0 | 1 => domain.into_iter().dedup().collect(),
        _ => values,
    }
}

// --- [CONTINUOUS]

impl Scale for [f64; 2] {
    type Value = f64;

    fn fraction(&self, &value: &f64) -> Option<f64> {
        let [start, end] = *self;
        let span = end - start;
        let offset = value - start;
        match (offset, span) {
            (offset, span) if offset.is_finite() && span.is_finite() => fraction(offset, span),
            _ if start.is_finite() && end.is_finite() => fraction(value.midpoint(-start), end.midpoint(-start)),
            _ => None,
        }
    }

    fn interpolate(&self, fraction: f64) -> Option<f64> {
        let [start, end] = *self;
        let value = match fraction {
            0.0 => start,
            1.0 => end,
            _ => match end - start {
                span if span.is_finite() => span.mul_add(fraction, start),
                _ => start.mul_add(1.0 - fraction, end * fraction),
            },
        };
        value.is_finite().then_some(value)
    }

    fn ticks(&self, intervals: usize) -> Vec<f64> { positions(*self, ticks::linear(*self, intervals)) }
}

impl<T: Transform, const N: usize> Scale for Continuous<T, f64, N> {
    type Value = f64;

    fn fraction(&self, &value: &f64) -> Option<f64> { self.admits(value).then(|| self.ends().fraction(&self.apply(value)))? }

    fn interpolate(&self, fraction: f64) -> Option<f64> {
        let value = match fraction {
            0.0 => *self.get_domain().first()?,
            1.0 => *self.get_domain().last()?,
            _ => self.invert(self.ends().interpolate(fraction)?),
        };
        self.admits(value).then_some(value)
    }

    fn ticks(&self, intervals: usize) -> Vec<f64> { self.ticks(intervals) }
}

impl Scale for [Decimal; 2] {
    type Value = Decimal;

    fn fraction(&self, &value: &Decimal) -> Option<f64> {
        let [start, end] = *self;
        let distance = |endpoint: Decimal| match endpoint.checked_sub(start) {
            Some(delta) => f64::try_from(delta),
            None => Ok(f64::try_from(endpoint)? - f64::try_from(start)?),
        };
        match [value, end].try_map(distance) {
            Ok([offset, span]) => fraction(offset, span),
            Err(_) => None,
        }
    }

    fn interpolate(&self, fraction: f64) -> Option<Decimal> {
        let [start, end] = *self;
        let weight = Decimal::try_from(fraction).ok()?;
        match end.checked_sub(start) {
            Some(span) => start.checked_add(span.checked_mul(weight)?),
            None => start.checked_mul(Decimal::ONE.checked_sub(weight)?)?.checked_add(end.checked_mul(weight)?),
        }
    }

    fn ticks(&self, intervals: usize) -> Vec<Decimal> {
        let [start, end] = *self;
        let step = end.checked_sub(start).and_then(|span| match f64::try_from(span) {
            Ok(span) => {
                let step = ticks::tick_step(0.0, span, intervals as f64);
                Decimal::try_from(step).ok()?.round((-step.abs().log10()).ceil().to_int_checked()?)
            }
            Err(_) => None,
        });
        let first = step.and_then(|step| {
            let offset = start.checked_rem_euclid(step)?;
            match start.cmp(&end) {
                core::cmp::Ordering::Less if !offset.is_zero() => start.checked_add(step.checked_sub(offset)?),
                _ => start.checked_sub(offset),
            }
        });
        let values = iter::successors(first, |value| value.checked_add(step?).filter(|next| next != value)).take_while(|value| (start.min(end)..=start.max(end)).contains(value)).collect();
        positions(*self, values)
    }
}

// --- [DISCRETE]

macro_rules! discrete {
    ($($value:ty => $read:path, $write:path, $ticks:path);+ $(;)?) => {$(
        impl Scale for [$value; 2] {
            type Value = $value;

            fn fraction(&self, &value: &$value) -> Option<f64> {
                let [start, end] = self.map($read);
                fraction(($read(value) - start) as f64, (end - start) as f64)
            }

            fn interpolate(&self, fraction: f64) -> Option<$value> {
                let [start, end] = self.map($read);
                let value = match fraction {
                    0.0 => start,
                    1.0 => end,
                    _ => start.checked_add((fraction * (end - start) as f64).round().to_int_checked()?)?,
                };
                $write(value)
            }

            fn ticks(&self, intervals: usize) -> Vec<$value> {
                positions(*self, $ticks(self.map($read), intervals).filter_map($write).collect())
            }
        }
    )+};
}

discrete!(
    i64 => i128::from, i128::checked_cast::<i64>, integers;
    u64 => i128::from, i128::checked_cast::<u64>, integers;
    Timestamp => Timestamp::as_nanosecond, instant, calendar;
);

fn integers([start, end]: [i128; 2], intervals: usize) -> impl Iterator<Item = i128> {
    let delta = end - start;
    let step = ticks::tick_step(0.0, delta.abs() as f64, intervals.max(1) as f64).max(1.0).to_int_strict::<i128>();
    let direction = delta.signum();
    let first = start + direction * (-direction * start).rem_euclid(step);
    iter::successors(Some(first), move |value| value.checked_add(direction * step).filter(|next| next != value)).take_while(move |value| (start.min(end)..=start.max(end)).contains(value))
}

// --- [CALENDAR]

impl Scale for time::Time {
    type Value = Timestamp;

    fn fraction(&self, &value: &Timestamp) -> Option<f64> {
        let time = zink_d3::jiff::Timestamp::constant(value.as_second(), value.subsec_nanosecond());
        self.get_range().fraction(&self.apply(time))
    }

    fn interpolate(&self, fraction: f64) -> Option<Timestamp> {
        let time = match fraction {
            0.0 => self.get_domain()[0],
            1.0 => self.get_domain()[1],
            _ => self.invert(self.get_range().interpolate(fraction)?),
        };
        Some(timestamp(time))
    }

    fn ticks(&self, intervals: usize) -> Vec<Timestamp> { self.ticks(intervals).into_iter().map(timestamp).collect() }
}

fn calendar(domain: [i128; 2], intervals: usize) -> impl Iterator<Item = i128> {
    match domain.try_map(zink_d3::jiff::Timestamp::from_nanosecond) {
        Ok([start, end]) => time::utc_ticks(start, end, intervals),
        Err(zink_d3::jiff::Error { .. }) => Vec::new(),
    }
    .into_iter()
    .map(zink_d3::jiff::Timestamp::as_nanosecond)
}

fn instant(nanoseconds: i128) -> Option<Timestamp> {
    Timestamp::from_nanosecond(nanoseconds).inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "calendar tick outside the timestamp range")).ok()
}

fn timestamp(time: zink_d3::jiff::Timestamp) -> Timestamp { Timestamp::constant(time.as_second(), time.subsec_nanosecond()) }

// --- [CATEGORICAL]

impl<T: Clone + Eq + Hash, S: BuildHasher> Scale for IndexSet<T, S> {
    type Value = T;

    fn fraction(&self, value: &T) -> Option<f64> { Some((self.get_index_of(value)? as f64 + 0.5) / self.len() as f64) }

    fn interpolate(&self, fraction: f64) -> Option<T> {
        match fraction {
            1.0 => self.last(),
            0.0..1.0 => self.get_index((fraction * self.len() as f64).to_int_checked()?),
            _ => None,
        }
        .cloned()
    }

    fn ticks(&self, _: usize) -> Vec<T> { self.iter().cloned().collect() }
}

macro_rules! categorical {
    ($($scale:ident),+) => {$(
        impl<T: Clone + PartialEq + core::fmt::Display> Scale for $scale<T> {
            type Value = T;

            fn fraction(&self, value: &T) -> Option<f64> {
                self.ends().fraction(&self.position(value, 0.0)?)
            }

            fn interpolate(&self, fraction: f64) -> Option<T> {
                (0.0..=1.0).contains(&fraction).then_some(())?;
                let keys = self.get_domain();
                let first = self.position(keys.first()?, 0.0)?;
                let [start, end] = self.ends();
                let offset = (self.ends().interpolate(fraction)? - first) * (end - start).signum();
                let index = (offset / self.step()).round().to_int_saturating::<usize>().min(keys.len() - 1);
                Some(keys[index].clone())
            }

            fn ticks(&self, _: usize) -> Vec<T> { self.get_domain().to_vec() }
        }
    )+};
}

categorical!(Band, Point);
