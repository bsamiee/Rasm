use core::cmp::Ordering;
use core::marker::PhantomData;
use core::num::NonZero;
use core::ops::ControlFlow;
use core::range::{Range, RangeInclusive};
use core::time::Duration;

use average::Covariance;
use ndarray::{Array1, ArrayView1, Axis, CowArray, Slice};
use uom::si::f64::{Ratio, Time};
use uom::si::frequency::hertz;
use uom::si::ratio::ratio;
use uom::si::time::second;

use crate::convolution::{Boundary, Product, convolve};
use crate::{Lagged, Rate, Samples, Series, SpectraError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Lundeby {
    pub interval: Time = Time { dimension: PhantomData, units: PhantomData, value: 0.030 },
    pub noise_fraction: f64 = 0.1,
    pub headroom: f64 = 10.0,
    pub range: f64 = 20.0,
    pub drop: f64 = 2.0,
    pub iterations: NonZero<u8> = NonZero::new(5).unwrap(),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Decay {
    pub mut(self) curve: Lagged,
    pub mut(self) noise: Option<Ratio>,

    onset: usize,
    headroom: f64,
    energy: Array1<f64>,
    total: f64,
    remainder: f64,
    attenuation: Option<f64>,
    peak: f64,
    moment: f64,
}

impl Decay {
    pub fn new(response: &Series, truncation: Option<Lundeby>) -> Result<Self, SpectraError> {
        const ONSET: f64 = 1.0e-2;
        let peak = response.samples.peak();
        let signal_end = response.samples.iter().rposition(|&sample| sample != 0.0).ok_or(SpectraError::Silent)?;
        let powers = response.samples.iter().take(signal_end + 1).map(|sample| (sample / peak).powi(2));
        let onset = powers.clone().take_while(|&power| power < ONSET).count();
        let squared = powers.skip(onset).collect::<Array1<f64>>();

        let headroom = truncation.unwrap_or(Lundeby { .. }).headroom;
        let crossing = |noise: f64, [intercept, slope]: [f64; 2]| (level(noise) - intercept) / slope;
        let truncated = |lundeby: Lundeby| -> Result<(f64, [f64; 2]), SpectraError> {
            (lundeby.noise_fraction <= 1.0
                && [lundeby.interval.get::<second>(), lundeby.noise_fraction, headroom, lundeby.range, lundeby.drop].into_iter().all(|value| value.is_finite() && value > 0.0))
            .ok_or(SpectraError::Lundeby { lundeby })?;
            let noise_start = ((1.0 - lundeby.noise_fraction) * squared.len() as f64).min((squared.len() - 1) as f64);
            let floor = |from: f64| squared.slice_axis(Axis(0), Slice::from(from.min(noise_start).to_int_saturating::<usize>()..)).mean().filter(|&noise| noise > 0.0);
            let mut levels = Vec::new();
            let mut estimate = |iteration: u8, noise: Option<f64>, width: f64, span: f64| {
                let refused = || SpectraError::Truncation { iteration: usize::from(iteration) };
                let noise = noise.ok_or_else(refused)?;
                let size = width.round().to_int_saturating::<usize>().max(1);
                levels.clear();
                levels.extend(squared.exact_chunks(size).into_iter().filter_map(|window| window.mean()).map(level));
                let (loudest, _) = levels.iter().enumerate().max_by(|(_, left), (_, right)| left.total_cmp(right)).ok_or_else(refused)?;
                let bottom = level(noise) + headroom;
                let (first, [intercept, slope], _) = regression(levels[loudest..].iter().copied(), RangeInclusive { start: bottom + span, last: bottom }).ok_or_else(refused)?;
                let spacing = size as f64;
                let origin = (loudest as f64 + first as f64).mul_add(spacing, (spacing - 1.0) / 2.0);
                Ok((noise, [slope.mul_add(-origin / spacing, intercept), slope / spacing]))
            };
            let preliminary = estimate(0, floor(noise_start), (lundeby.interval * *response.rate).get::<ratio>(), f64::INFINITY)?;
            (1..lundeby.iterations.get())
                .try_fold(preliminary, |(noise, decay @ [_, slope]), iteration| {
                    let width = lundeby.drop / -slope;
                    match estimate(iteration, floor(crossing(noise, decay) - headroom / slope), width, lundeby.range) {
                        Ok(state @ (next, late)) if (crossing(next, late) - crossing(noise, decay)).abs() < width => ControlFlow::Break(Ok(state)),
                        Ok(state) => ControlFlow::Continue(state),
                        Err(error) => ControlFlow::Break(Err(error)),
                    }
                })
                .map_continue(Ok)
                .into_value()
        };
        let fitted = truncation.map(truncated).transpose()?;

        let last = squared.len() - 1;
        let end = fitted.map_or(last, |(noise, decay)| crossing(noise, decay).round().to_int_saturating::<usize>().min(last));
        let nepers = core::f64::consts::LN_10 / 10.0;
        let attenuation = fitted.map(|(_, [_, slope])| slope * nepers);
        let tail = attenuation.map_or(0.0, |slope| slope.exp() / -slope.exp_m1());
        let remainder = fitted.map_or(0.0, |(_, [intercept, slope])| (slope.mul_add(end as f64, intercept) * nepers).exp() * tail);
        let energy = squared.slice_axis_move(Axis(0), Slice::from(..=end));
        let mut integral = energy.clone();
        integral.invert_axis(Axis(0));
        integral.accumulate_axis_inplace(Axis(0), |&later, sum| *sum += later);
        integral.invert_axis(Axis(0));
        let total = integral[0] + remainder;
        let moment = energy.iter().enumerate().map(|(index, &power)| index as f64 * power).sum::<f64>();
        let moment = remainder.mul_add(energy.len() as f64 + tail, moment);
        Ok(Self {
            curve: Lagged { lag: onset as f64 / *response.rate, series: Series { rate: response.rate, samples: Samples::try_new(integral.mapv_into(|sum| (sum + remainder) / total))? } },
            noise: fitted.map(|(noise, _)| Ratio::new::<ratio>(noise)),
            onset,
            headroom,
            energy,
            total,
            remainder,
            attenuation,
            peak,
            moment,
        })
    }

    // --- [MONAURAL_METRICS]

    #[must_use]
    pub fn centre(&self) -> Time { self.moment / self.total / *self.curve.series.rate }

    #[must_use]
    pub fn reverberation(&self, range: RangeInclusive<f64>) -> Option<Reverberation> {
        let floor = range.last - self.headroom;
        let samples = &self.curve.series.samples;
        (self.noise.is_none_or(|noise| level(noise.get::<ratio>()) <= floor) && samples.last().is_some_and(|&end| level(end) <= floor))
            .then(|| regression(samples.iter().copied().map(level), range))
            .flatten()
            .map(|(_, [_, slope], nonlinearity)| Reverberation { time: -60.0 / slope / *self.curve.series.rate, nonlinearity: Ratio::new::<ratio>(nonlinearity) })
    }

    pub fn clarity(&self, early: Time) -> Result<f64, SpectraError> {
        match split(self, early)? {
            [early_energy, late_energy] if early_energy > 0.0 && late_energy > 0.0 => Ok(level(early_energy) - level(late_energy)),
            [_, _] => Err(SpectraError::Split { early }),
        }
    }

    pub fn definition(&self, early: Time) -> Result<Ratio, SpectraError> { split(self, early).map(|[early_energy, late_energy]| Ratio::new::<ratio>(early_energy / (early_energy + late_energy))) }

    pub fn strength(&self, reference: &Series) -> Result<f64, SpectraError> {
        energy_level(reference.samples.iter(), reference.rate)
            .ok_or(SpectraError::Silent)
            .map(|free| 2.0_f64.mul_add(level(self.peak), level(self.total)) - level(self.curve.series.rate.get::<hertz>()) - free)
    }

    // --- [SPATIAL_METRICS]

    pub fn interaural(&self, left: &Series, right: &Series, window: Range<Time>, maximum_lag: Duration) -> Result<Ratio, SpectraError> {
        let rate = self.curve.series.rate.matched(left.rate)?.matched(right.rate)?;
        let count = left.samples.len().min(right.samples.len());
        let [start, end] = window_offsets(self, window)?.map(|index| index.min(count));
        let [(left, left_norm), (right, right_norm)] = [left, right].try_map(|series| {
            let samples = series.samples.slice_axis(Axis(0), Slice::from(start..end));
            let energy = samples.dot(&samples);
            match energy {
                energy if energy.is_normal() && energy <= f64::MAX / 4.0 => Ok((CowArray::from(samples), energy.sqrt())),
                _ => {
                    let scale = samples.iter().map(|sample| sample.abs()).fold(0.0, f64::max);
                    (scale > 0.0).ok_or(SpectraError::Silent)?;
                    let scaled = samples.mapv(|sample| sample / scale);
                    let norm = scaled.dot(&scaled).sqrt();
                    Ok::<_, SpectraError>((CowArray::from(scaled), norm))
                }
            }
        })?;

        let reach = (maximum_lag.as_secs_f64() * rate.get::<hertz>()).round().to_int_saturating::<usize>().min(end - start - 1);
        let correlation = |lag: usize, head: ArrayView1<'_, f64>, tail: ArrayView1<'_, f64>| {
            let overlap = tail.len() - lag;
            head.slice_axis(Axis(0), Slice::from(..overlap)).dot(&tail.slice_axis(Axis(0), Slice::from(lag..))).abs()
        };
        let length = end - start;
        let normalized = match reach {
            reach if reach > 3 * length.ilog2() as usize => {
                let [left, right] = [(left, left_norm), (right, right_norm)]
                    .try_map(|(samples, norm)| Samples::try_new(samples.into_owned().mapv_into(|sample| sample / norm)).map(|samples| Series { rate, samples }))?;
                let response = convolve(&left, &right, Product::Correlation, Boundary { .. })?;
                response.series.samples.iter().skip(length - 1 - reach).take(2 * reach + 1).map(|sample| sample.abs()).fold(0.0, f64::max)
            }
            _ => {
                let [left, right] = [left.view(), right.view()];
                (1..=reach).fold(left.dot(&right).abs(), |peak, lag| peak.max(correlation(lag, left, right)).max(correlation(lag, right, left))) / left_norm / right_norm
            }
        };
        Ok(Ratio::new::<ratio>(normalized.min(1.0)))
    }

    pub fn lateral(&self, figure: &Series, reference: &Series, window: Range<Time>) -> Result<Lateral, SpectraError> {
        self.curve.series.rate.matched(figure.rate)?;
        let [start, end] = window_offsets(self, window)?;
        let free = energy_level(reference.samples.iter(), reference.rate).ok_or(SpectraError::Silent)?;
        let [omni, _] = split(self, window.end)?;
        let late = energy_level(figure.samples.iter().skip(end), figure.rate).ok_or(SpectraError::Split { early: window.end })?;
        (omni > 0.0).ok_or(SpectraError::Split { early: window.end })?;
        let [fraction, cosine] = figure
            .samples
            .iter()
            .enumerate()
            .take(end)
            .skip(start)
            .fold([0.0; 2], |[fraction, cosine], (index, sample)| {
                let normalized = sample / self.peak;
                let aligned = self.energy.get(index - self.onset).map_or(0.0, |power| (normalized * power.sqrt()).abs());
                [normalized.mul_add(normalized, fraction), cosine + aligned]
            })
            .map(|value| Ratio::new::<ratio>(value / omni));
        Ok(Lateral { fraction, cosine, level: late - free })
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Reverberation {
    pub time: Time,
    pub nonlinearity: Ratio,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Lateral {
    pub fraction: Ratio,
    pub cosine: Ratio,
    pub level: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TIME_WINDOWS]

fn split(decay: &Decay, early: Time) -> Result<[f64; 2], SpectraError> {
    let boundary = sample_offset(decay, early)?;
    let index = boundary.to_int_saturating::<usize>();
    let late = decay
        .curve
        .series
        .samples
        .get(index)
        .map_or_else(|| decay.attenuation.map_or(0.0, |slope| decay.remainder * (slope * (boundary - decay.energy.len() as f64)).exp()), |fraction| fraction * decay.total);
    let prior = match index {
        index if index < decay.energy.len() && late > decay.total / 2.0 => decay.energy.slice_axis(Axis(0), Slice::from(..index)).sum(),
        _ => decay.total - late,
    };
    Ok([prior, late])
}

fn window_offsets(decay: &Decay, window: Range<Time>) -> Result<[usize; 2], SpectraError> {
    (window.start <= window.end).ok_or(SpectraError::Split { early: window.start })?;
    [window.start, window.end].try_map(|time| sample_offset(decay, time).map(|offset| decay.onset.saturating_add(offset.to_int_saturating::<usize>())))
}

fn sample_offset(decay: &Decay, time: Time) -> Result<f64, SpectraError> {
    (time.is_finite() && time >= Time::default()).ok_or(SpectraError::Split { early: time })?;
    Ok((time * *decay.curve.series.rate).get::<ratio>().round())
}

// --- [LEVELS]

fn regression(levels: impl Iterator<Item = f64>, range: RangeInclusive<f64>) -> Option<(usize, [f64; 2], f64)> {
    let mut levels = levels.enumerate().skip_while(|&(_, level)| level.partial_cmp(&range.start).is_none_or(Ordering::is_gt)).peekable();
    let first = levels.peek()?.0;
    let moments = levels.take_while(|&(_, level)| level >= range.last).map(|(index, level)| ((index - first) as f64, level)).collect::<Covariance>();
    let slope = moments.sample_covariance() / moments.sample_variance_x();
    let intercept = slope.mul_add(-moments.mean_x(), moments.mean_y());
    (slope < 0.0).then(|| (first, [intercept, slope], moments.pearson().powi(2).mul_add(-1.0, 1.0).max(0.0)))
}

fn energy_level<'sample>(samples: impl Iterator<Item = &'sample f64> + Clone, rate: Rate) -> Option<f64> {
    let peak = samples.clone().map(|sample| sample.abs()).fold(0.0, f64::max);
    (peak > 0.0).then(|| {
        let energy = samples.map(|sample| (sample / peak).powi(2)).sum();
        2.0_f64.mul_add(level(peak), level(energy)) - level(rate.get::<hertz>())
    })
}

fn level(quotient: f64) -> f64 { 10.0 * quotient.log10() }
