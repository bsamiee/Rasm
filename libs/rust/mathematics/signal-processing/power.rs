use core::alloc::Layout;
use core::borrow::Borrow;
use core::f64::consts::SQRT_2;
use core::num::NonZero;
use core::{array, fmt, iter};
use std::sync::Arc;

use apodize::{blackman_iter, cosine_iter, hamming_iter, hanning_iter, nuttall_iter, triangular_iter};
use itertools::Itertools as _;
use ndarray::{Array1, Array2, ArrayView1, ArrayViewMut1, Axis, Slice, Zip};
use num_complex::Complex;
use rayon::iter::{IndexedParallelIterator as _, IntoParallelIterator as _, ParallelIterator as _};
use realfft::{FftError, RealFftPlanner, RealToComplex};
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

impl Welch {
    pub fn prepare(self, rate: Rate, samples: usize) -> Result<WelchPlan, SpectraError> {
        let Self { segment, hop, padding, taper, scaling, .. } = self;
        let length = segment.get();
        let size = segment.checked_add(padding).filter(|size| (2..=samples).contains(&length) && Layout::array::<Complex<f64>>(size.get()).is_ok()).ok_or(SpectraError::Segment {
            segment,
            padding,
            samples,
        })?;

        let periodic = length + 1;
        let [two, three, four] = const { [NonZero::new(2).unwrap(), NonZero::new(3).unwrap(), NonZero::new(4).unwrap()] };
        let (weights, overlap): (Array1<f64>, _) = match taper {
            Taper::Rectangular => (Array1::ones(length), NonZero::<usize>::MIN),
            Taper::Triangular => (triangular_iter(periodic).take(length).collect(), two),
            Taper::Hann => (hanning_iter(periodic).take(length).collect(), two),
            Taper::Hamming => (hamming_iter(periodic).take(length).collect(), two),
            Taper::BlackmanHarris => (blackman_iter(periodic).take(length).collect(), three),
            Taper::Nuttall => (nuttall_iter(periodic).take(length).collect(), three),
            Taper::FlatTop => (cosine_iter(0.217_06, 0.421_03, 0.282_94, 0.078_97, periodic).take(length).collect(), four),
        };

        let normalization = match scaling {
            Scaling::Density => weights.dot(&weights).sqrt() * rate.get::<hertz>().sqrt(),
            Scaling::Spectrum => weights.sum(),
        };
        Ok(WelchPlan { rate, options: self, hop: hop.unwrap_or_else(|| segment.div_ceil(overlap)), weights: weights / normalization, transform: RealFftPlanner::new().plan_fft_forward(size.get()) })
    }
}

pub struct WelchPlan {
    rate: Rate,
    options: Welch,
    hop: NonZero<usize>,
    weights: Array1<f64>,
    transform: Arc<dyn RealToComplex<f64>>,
}

impl WelchPlan {
    #[must_use]
    pub fn frequencies(&self) -> Array1<Frequency> { frequencies(self.rate, self.options.segment.saturating_add(self.options.padding), Transform::Real) }

    // --- [SPECTRAL_ESTIMATES]

    pub fn estimate(&self, samples: &Samples) -> Result<Spectrum, SpectraError> {
        let powers = self.averaged([samples], |[bin]| [bin.norm_sqr()])?.into_flattened();
        Ok(Spectrum { frequencies: self.frequencies(), powers: powers.into(), scaling: self.options.scaling })
    }

    pub fn spectrogram(&self, samples: &Samples) -> Result<Spectrogram, SpectraError> {
        let count = self.count(samples.len())?;
        let powers = self.periodograms([samples], count, |[bin]| bin.norm_sqr())?;
        Ok(Spectrogram { times: Array1::from_shape_fn(count, |frame| self.centre(frame)), frequencies: self.frequencies(), powers })
    }

    pub fn transfer(&self, input: &Samples, output: &Samples) -> Result<Transfer, SpectraError> {
        let estimated = self.averaged([input, output], |[from, to]| {
            let product = from.conj() * to;
            [from.norm_sqr(), to.norm_sqr(), product.re, product.im]
        })?;
        let frequencies = self.frequencies();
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

    fn periodograms<T, const N: usize>(&self, channels: [&Samples; N], count: usize, project: impl Fn([Complex<f64>; N]) -> T + Sync) -> Result<Array2<T>, SpectraError>
    where T: Copy + Default + Send + Sync {
        let bins = self.transform.complex_len();
        let Welch { segment, padding, .. } = self.options;
        let samples = channels.iter().map(|samples| samples.len()).min().unwrap_or_default();
        count.checked_mul(bins).filter(|&size| Layout::array::<T>(size).is_ok()).ok_or(SpectraError::Segment { segment, padding, samples })?;
        let mut output = Array2::default((count, bins));
        let batch = count.div_ceil(rayon::current_num_threads());
        output.axis_chunks_iter_mut(Axis(0), batch).into_par_iter().enumerate().try_for_each(|(block, mut rows)| {
            let first = block * batch;
            self.visit(channels, first..first + rows.nrows(), |frame, spectra| {
                rows.row_mut(frame - first).iter_mut().set_from(projected(spectra, &project));
            })
        })?;
        Ok(output)
    }

    fn averaged<const N: usize, const P: usize>(&self, channels: [&Samples; N], project: impl Fn([Complex<f64>; N]) -> [f64; P] + Sync) -> Result<Vec<[f64; P]>, SpectraError>
    where [f64; P]: Default {
        let count = self.count(channels.iter().map(|samples| samples.len()).min().unwrap_or_default())?;
        match self.options.average {
            Average::Mean => {
                let mut sums = vec![[0.0; P]; self.transform.complex_len()];
                self.visit(channels, 0..count, |_, spectra| {
                    iter::zip(sums.iter_mut().flatten(), projected(spectra, &project).flatten()).for_each(|(sum, value)| *sum += value);
                })?;
                sums.iter_mut().flatten().for_each(|sum| *sum /= count as f64);
                Ok(sums)
            }
            Average::Median => {
                let periods = self.periodograms(channels, count, project)?;
                let bias = (1..=(count - 1) / 2).map(|term| (term * 2) as f64).map(|even| (even + 1.0).recip() - even.recip()).sum::<f64>() + 1.0;
                Ok(periods.axis_iter(Axis(1)).into_par_iter().map_init(|| Vec::with_capacity(count), |ordered, bin| medians(ordered, bin, bias)).collect())
            }
        }
    }

    // --- [FRAME_PROCESSING]

    pub fn frames(&self, samples: &Samples, mut visit: impl FnMut(Time, &[Complex<f64>])) -> Result<(), SpectraError> {
        self.visit([samples], 0..self.count(samples.len())?, |frame, [spectrum]| visit(self.centre(frame), spectrum)).map_err(SpectraError::from)
    }

    fn count(&self, samples: usize) -> Result<usize, SpectraError> {
        let Welch { segment, padding, .. } = self.options;
        samples.checked_sub(segment.get()).map(|span| span / self.hop + 1).ok_or(SpectraError::Segment { segment, padding, samples })
    }

    fn centre(&self, frame: usize) -> Time { ((frame * self.hop.get()) as f64 + self.weights.len() as f64 / 2.0) / *self.rate }

    fn visit<const N: usize>(&self, channels: [&Samples; N], mut frames: core::ops::Range<usize>, mut visit: impl FnMut(usize, &[Vec<Complex<f64>>; N])) -> Result<(), FftError> {
        let mut time = self.transform.make_input_vec();
        let mut spectra = array::from_fn(|_| self.transform.make_output_vec());
        let mut scratch = self.transform.make_scratch_vec();
        let positive = positive_bins(self.transform.len());
        frames.try_for_each(|index| {
            let start = index * self.hop.get();
            let window = Slice::from(start..start + self.weights.len());
            iter::zip(channels, &mut spectra).try_for_each(|(channel, spectrum)| {
                self.window(channel.slice_axis(Axis(0), window), &mut time);
                self.transform.process_with_scratch(&mut time, spectrum, &mut scratch)?;
                spectrum[positive.clone()].iter_mut().for_each(|bin| *bin *= SQRT_2);
                Ok::<_, FftError>(())
            })?;
            visit(index, &spectra);
            Ok(())
        })
    }

    fn window(&self, window: ArrayView1<'_, f64>, frame: &mut [f64]) {
        let length = self.weights.len();
        let width = length as f64;
        let position = |index: usize| index as f64 - (width - 1.0) / 2.0;
        let offset = self.options.detrend.map_or_default(|_| window.sum() / width);
        let slope = match self.options.detrend {
            None | Some(Trend::Constant) => 0.0,
            Some(Trend::Linear) => {
                let moment = window.iter().zip(window.iter().rev()).take(length / 2).enumerate().map(|(index, (&first, &last))| (first - last) * position(index)).sum::<f64>();
                moment / (width * width.mul_add(width, -1.0) / 12.0)
            }
        };

        let (signal, padding) = frame.split_at_mut(length);
        padding.fill(0.0);
        Zip::indexed(ArrayViewMut1::from(signal)).and(&window).and(&self.weights).for_each(|index, tapered, &sample, &weight| {
            *tapered = slope.mul_add(-position(index), sample - offset) * weight;
        });
    }
}

impl fmt::Debug for WelchPlan {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.debug_tuple(stringify!(WelchPlan)).field(&self.rate).field(&self.options).field(&self.hop).finish_non_exhaustive() }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Spectrum {
    pub frequencies: Array1<Frequency>,
    pub powers: Array1<f64>,
    pub scaling: Scaling,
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

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn estimate(series: &Series, welch: Welch) -> Result<Spectrum, SpectraError> { welch.prepare(series.rate, series.samples.len())?.estimate(&series.samples) }

pub fn spectrogram(series: &Series, welch: Welch) -> Result<Spectrogram, SpectraError> { welch.prepare(series.rate, series.samples.len())?.spectrogram(&series.samples) }

pub fn transfer(input: &Series, output: &Series, welch: Welch) -> Result<Transfer, SpectraError> {
    welch.prepare(input.rate.matched(output.rate)?, input.samples.len().min(output.samples.len()))?.transfer(&input.samples, &output.samples)
}

fn projected<const N: usize, T>(spectra: &[Vec<Complex<f64>>; N], project: impl Fn([Complex<f64>; N]) -> T) -> impl ExactSizeIterator<Item = T> {
    let channels = spectra.each_ref();
    (0..spectra.first().map_or(0, Vec::len)).map(move |bin| project(channels.map(|spectrum| spectrum[bin])))
}

fn medians<const P: usize>(ordered: &mut Vec<f64>, bin: ArrayView1<'_, [f64; P]>, bias: f64) -> [f64; P] {
    array::from_fn(|term| {
        ordered.clear();
        ordered.extend(bin.iter().map(|sample| sample[term]));
        let (lower, &mut upper, _) = ordered.select_nth_unstable_by(bin.len() / 2, f64::total_cmp);
        let middle = match bin.len() % 2 {
            0 => lower.iter().copied().max_by(f64::total_cmp).unwrap_or(upper).midpoint(upper),
            _ => upper,
        };
        middle / bias
    })
}
