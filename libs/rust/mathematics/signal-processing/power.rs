use core::alloc::Layout;
use core::borrow::Borrow;
use core::f64::consts::SQRT_2;
use core::num::NonZero;
use core::{array, iter};

use apodize::{blackman_iter, cosine_iter, hamming_iter, hanning_iter, nuttall_iter, triangular_iter};
use ndarray::{Array1, Array2, ArrayView1, ArrayViewMut1, Axis, Slice, Zip};
use num_complex::Complex;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use realfft::{FftError, RealFftPlanner};
use uom::si::f64::{Frequency, Time};
use uom::si::frequency::hertz;

use crate::transforms::{Transform, frequencies, positive_bins};
use crate::{Band, Rate, Samples, Series, SpectraError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Taper {
    Rectangular,
    Triangular,
    Hann,
    Hamming,
    BlackmanHarris,
    Nuttall,
    FlatTop,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Trend {
    Constant,
    Linear,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Scaling {
    Density,
    Spectrum,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Average {
    Mean,
    Median,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Welch {
    pub segment: NonZero<usize>,
    pub hop: Option<NonZero<usize>> = None,
    pub padding: usize = 0,
    pub taper: Taper = Taper::Hann,
    pub detrend: Option<Trend> = Some(Trend::Constant),
    pub scaling: Scaling = Scaling::Density,
    pub average: Average = Average::Mean,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Spectrum {
    pub frequencies: Array1<Frequency>,
    pub powers: Array1<f64>,
    pub scaling: Scaling,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Spectrogram {
    pub times: Array1<Time>,
    pub frequencies: Array1<Frequency>,
    pub powers: Array2<f64>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Transfer {
    pub coherence: Array1<f64>,
    pub response: Array1<Complex<f64>>,
    pub frequencies: Array1<Frequency>,
    pub cross: Array1<Complex<f64>>,
}

struct Frames<T> {
    values: Array2<T>,
    frequencies: Array1<Frequency>,
    hop: NonZero<usize>,
    count: usize,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn estimate(series: &Series, welch: Welch) -> Result<Spectrum, SpectraError> {
    let Frames { values, frequencies, count, .. } = frames(series.rate, [&series.samples], welch, Some(welch.average), power)?;
    let (powers, _) = averaged::<_, 1>(&values, welch.average, count, |&value, _| value).into_raw_vec_and_offset();
    Ok(Spectrum { frequencies, powers: powers.into_flattened().into(), scaling: welch.scaling })
}

pub fn spectrogram(series: &Series, welch: Welch) -> Result<Spectrogram, SpectraError> {
    let Frames { values: powers, frequencies, hop, count } = frames(series.rate, [&series.samples], welch, None, power)?;
    let centre = welch.segment.get() as f64 / 2.0;
    Ok(Spectrogram { times: Array1::from_shape_fn(count, |frame| ((frame * hop.get()) as f64 + centre) / *series.rate), frequencies, powers })
}

pub fn transfer(input: &Series, output: &Series, welch: Welch) -> Result<Transfer, SpectraError> {
    let rate = input.rate.matched(output.rate)?;
    let Frames { values, frequencies, count, .. } = frames(rate, [&input.samples, &output.samples], welch, Some(welch.average), |sum: [f64; 4], [from, to]| {
        let product = from.conj() * to;
        let terms = [from.norm_sqr(), to.norm_sqr(), product.re, product.im];
        array::from_fn(|term| sum[term] + terms[term])
    })?;
    let estimated = averaged(&values, welch.average, count, |terms, term| terms[term]);
    drop(values);
    let (coherence, response, cross): (Vec<_>, Vec<_>, Vec<_>) = iter::zip(&frequencies, estimated)
        .map(|(&frequency, [from, to, re, im])| {
            (from > 0.0 && to > 0.0).ok_or(SpectraError::Power { frequency })?;
            let limit = from.sqrt() * to.sqrt();
            let product = Complex::new(re, im);
            let magnitude = product.norm();
            let fraction = magnitude / limit;
            let cross = product * (limit / magnitude).min(1.0);
            Ok((fraction.clamp(0.0, 1.0).powi(2), cross / from, cross))
        })
        .collect::<Result<_, SpectraError>>()?;
    Ok(Transfer { coherence: coherence.into(), response: response.into(), frequencies, cross: cross.into() })
}

impl Spectrum {
    #[must_use]
    pub fn banded<I>(&self, bands: I) -> Array1<f64>
    where I: IntoIterator<Item: Borrow<Band>> {
        let width = match self.scaling {
            Scaling::Density => self.frequencies.first().zip(self.frequencies.get(1)).map_or_default(|(&first, &second)| (second - first).get::<hertz>()),
            Scaling::Spectrum => 1.0,
        };
        let size = self.frequencies.len().min(self.powers.len());
        let sorted = self.frequencies.as_slice().map(|frequencies| &frequencies[..size]).filter(|frequencies| frequencies.is_sorted());
        bands
            .into_iter()
            .map(|band| {
                let band = band.borrow();
                let sum = match sorted {
                    Some(frequencies) => {
                        let start = frequencies.partition_point(|&frequency| frequency < band.start);
                        let end = start + frequencies[start..].partition_point(|&frequency| frequency <= band.last);
                        self.powers.slice_axis(Axis(0), Slice::from(start..end)).sum()
                    }
                    None => iter::zip(&self.frequencies, &self.powers).filter(|(frequency, _)| band.contains(*frequency)).map(|(_, power)| *power).sum(),
                };
                sum * width
            })
            .collect()
    }
}

fn power(sum: f64, [bin]: [Complex<f64>; 1]) -> f64 { sum + bin.norm_sqr() }

fn frames<T, const N: usize>(rate: Rate, series: [&Samples; N], welch: Welch, average: Option<Average>, accumulate: impl Fn(T, [Complex<f64>; N]) -> T + Sync) -> Result<Frames<T>, SpectraError>
where T: Copy + Default + Send {
    let Welch { segment, hop, padding, taper, detrend, scaling, .. } = welch;
    let (length, samples) = (segment.get(), series.iter().map(|samples| samples.len()).min().unwrap_or_default());
    let refused = || SpectraError::Segment { segment, padding, samples };
    let transform = segment.checked_add(padding).filter(|size| (2..=samples).contains(&length) && Layout::array::<Complex<f64>>(size.get()).is_ok()).ok_or_else(refused)?;
    let periodic = length + 1;
    let (weights, overlap): (Array1<f64>, NonZero<usize>) = match taper {
        Taper::Rectangular => (Array1::ones(length), NonZero::<usize>::MIN),
        Taper::Triangular => (triangular_iter(periodic).take(length).collect(), const { NonZero::new(2).unwrap() }),
        Taper::Hann => (hanning_iter(periodic).take(length).collect(), const { NonZero::new(2).unwrap() }),
        Taper::Hamming => (hamming_iter(periodic).take(length).collect(), const { NonZero::new(2).unwrap() }),
        Taper::BlackmanHarris => (blackman_iter(periodic).take(length).collect(), const { NonZero::new(3).unwrap() }),
        Taper::Nuttall => (nuttall_iter(periodic).take(length).collect(), const { NonZero::new(3).unwrap() }),
        Taper::FlatTop => (cosine_iter(0.217_06, 0.421_03, 0.282_94, 0.078_97, periodic).take(length).collect(), const { NonZero::new(4).unwrap() }),
    };
    let hop = hop.unwrap_or_else(|| segment.div_ceil(overlap));
    let count = (samples - length) / hop + 1;
    let group = match average {
        Some(Average::Mean) => count.div_ceil(rayon::current_num_threads()),
        Some(Average::Median) | None => 1,
    };
    let normalization = match scaling {
        Scaling::Density => weights.dot(&weights).sqrt() * rate.get::<hertz>().sqrt(),
        Scaling::Spectrum => weights.sum(),
    };
    let weights = weights / normalization;
    let width = length as f64;
    let position = |index: usize| index as f64 - (width - 1.0) / 2.0;
    let spread = width * width.mul_add(width, -1.0) / 12.0;
    let handler = RealFftPlanner::<f64>::new().plan_fft_forward(transform.get());
    let bins = handler.complex_len();
    let positive = positive_bins(transform.get());
    let accumulate_bin = |spectra: &[Vec<Complex<f64>>; N], bin, sum| {
        let sides = if positive.contains(&bin) { SQRT_2 } else { 1.0 };
        accumulate(sum, array::from_fn(|channel| spectra[channel][bin] * sides))
    };
    let prepare = |channel: &Samples, start, frame: &mut [f64]| {
        let window = channel.slice_axis(Axis(0), Slice::from(start..start + length));
        let (offset, slope) = match detrend {
            None => (0.0, 0.0),
            Some(Trend::Constant) => (window.sum() / width, 0.0),
            Some(Trend::Linear) => {
                let moment = iter::zip(window.iter(), window.iter().rev()).take(length / 2).enumerate().map(|(index, (&first, &last))| (first - last) * position(index)).sum::<f64>();
                (window.sum() / width, moment / spread)
            }
        };
        frame[length..].fill(0.0);
        Zip::indexed(ArrayViewMut1::from(&mut frame[..length])).and(&window).and(&weights).for_each(|index, tapered, &sample, &weight| {
            *tapered = slope.mul_add(-position(index), sample - offset) * weight;
        });
    };
    let groups = count.div_ceil(group);
    groups.checked_mul(bins).filter(|&len| Layout::array::<T>(len).is_ok()).ok_or_else(refused)?;
    let mut values = Array2::default((groups, bins));
    Zip::indexed(values.rows_mut()).into_par_iter().try_for_each_init(
        || (handler.make_input_vec(), array::from_fn::<_, N, _>(|_| handler.make_output_vec()), handler.make_scratch_vec()),
        |(frame, spectra, scratch), (block, mut row)| {
            let first = block * group;
            (first..(first + group).min(count)).try_for_each(|index| {
                let start = index * hop.get();
                iter::zip(series, spectra.iter_mut()).try_for_each(|(channel, spectrum)| {
                    prepare(channel, start, frame);
                    handler.process_with_scratch(frame, spectrum, scratch)
                })?;
                row.iter_mut().enumerate().for_each(|(bin, sum)| *sum = accumulate_bin(spectra, bin, *sum));
                Ok::<_, FftError>(())
            })
        },
    )?;
    Ok(Frames { values, frequencies: frequencies(rate, transform, Transform::Real), hop, count })
}

fn averaged<T, const P: usize>(values: &Array2<T>, average: Average, count: usize, project: impl Fn(&T, usize) -> f64 + Sync) -> Array1<[f64; P]>
where T: Sync {
    let lanes = Zip::from(values.columns());
    let sum_frame = |sum: [f64; P], frame: &T| array::from_fn(|term| sum[term] + project(frame, term));
    let median = |ordered: &mut Vec<f64>, lane: ArrayView1<'_, T>, term| {
        ordered.clear();
        ordered.extend(lane.iter().map(|entry| project(entry, term)));
        let (lower, &mut upper, _) = ordered.select_nth_unstable_by(count / 2, f64::total_cmp);
        count.is_multiple_of(2).then_some(lower).and_then(|lower| lower.iter().copied().max_by(f64::total_cmp)).map_or(upper, |below| below.midpoint(upper))
    };
    match average {
        Average::Mean => lanes.par_map_collect(|lane| {
            let sum = lane.iter().fold([0.0_f64; P], sum_frame);
            sum.map(|value| value / count as f64)
        }),
        Average::Median => {
            let bias = (1..=(count - 1) / 2).map(|term| (term * 2) as f64).map(|even| (even + 1.0).recip() - even.recip()).sum::<f64>() + 1.0;
            let mut powers = Array1::from_elem(values.ncols(), [0.0_f64; P]);
            lanes.and(&mut powers).into_par_iter().for_each_init(
                || Vec::with_capacity(count),
                |ordered, (lane, power)| {
                    *power = array::from_fn(|term| median(ordered, lane, term) / bias);
                },
            );
            powers
        }
    }
}
