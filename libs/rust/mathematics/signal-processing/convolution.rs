use core::iter;
use core::num::NonZero;

use itertools::Itertools as _;
use ndarray::Array1;
use ndarray_conv::{BorderType, ConvFFTExt as _, ConvMode, Error, PaddingMode, ReverseKernel as _};
use num_complex::Complex;
use realfft::RealFftPlanner;

use crate::{Lagged, Rate, Samples, Series, SpectraError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Product {
    Convolution,
    Correlation,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Boundary {
    pub mode: ConvMode<1> = ConvMode::Full,
    pub padding: PaddingMode<1, f64> = PaddingMode::Zeros,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn convolve(data: &Series, kernel: &Series, product: Product, boundary: Boundary) -> Result<Lagged, SpectraError> {
    let Boundary { mode, padding } = boundary;
    let (samples, taps) = (data.samples.len(), kernel.samples.len());
    let sampling = data.rate.matched(kernel.rate)?;
    let ([front, back], stride) = match mode {
        ConvMode::Full => ([taps - 1; 2], 1),
        ConvMode::Same => ([taps / 2, (taps - 1) / 2], 1),
        ConvMode::Valid => ([0; 2], 1),
        ConvMode::Custom { padding: [side], strides: [stride] } => ([side; 2], stride),
        ConvMode::Explicit { padding: [sides], strides: [stride] } => (sides, stride),
    };
    let stride = NonZero::new(stride).ok_or(SpectraError::Stride)?;
    let borders = match padding {
        PaddingMode::Zeros => [BorderType::Zeros; 2],
        PaddingMode::Const(value) => [BorderType::Const(value); 2],
        PaddingMode::Reflect => [BorderType::Reflect; 2],
        PaddingMode::Replicate => [BorderType::Replicate; 2],
        PaddingMode::Circular => [BorderType::Circular; 2],
        PaddingMode::Custom([border]) => [border; 2],
        PaddingMode::Explicit([borders]) => borders,
    };
    let refused = || SpectraError::Boundary { sides: [front, back], samples, taps };
    let extends = iter::zip(borders, [front, back]).all(|(border, side)| match border {
        BorderType::Zeros | BorderType::Const(_) | BorderType::Replicate => true,
        BorderType::Reflect => side < samples,
        BorderType::Circular => side <= samples,
    });
    (extends && samples.checked_add(front).and_then(|padded| padded.checked_add(back)).is_some()).ok_or_else(refused)?;
    let rate = Rate::try_new(*sampling / stride.get() as f64)?;
    let (oriented, reach) = match product {
        Product::Convolution => (kernel.samples.reverse(), taps - 1),
        Product::Correlation => (kernel.samples.no_reverse(), 0),
    };
    let output = data.samples.conv_fft_par(oriented, mode, padding).map_err(|source| match source {
        Error::MismatchShape(_, [width]) => SpectraError::Boundary { sides: [front, back], samples, taps: width },
        Error::DataShape(_) | Error::KernelShape(_) => SpectraError::Empty,
    })?;
    Ok(Lagged { lag: (reach as f64 - front as f64) / *sampling, series: Series { rate, samples: Samples::try_new(output)? } })
}

pub fn deconvolve(recording: &Series, excitation: &Series, regularization: f64) -> Result<Lagged, SpectraError> {
    let (samples, taps) = (recording.samples.len(), excitation.samples.len());
    let rate = recording.rate.matched(excitation.rate)?;
    (regularization.is_finite() && regularization >= 0.0).ok_or(SpectraError::Regularization { regularization })?;
    let size = samples + taps - 1;
    let mut planner = RealFftPlanner::new();
    let forward = planner.plan_fft_forward(size);
    let inverse = planner.plan_fft_inverse(size);
    let mut response = forward.make_input_vec();
    let mut scratch = vec![Complex::ZERO; forward.get_scratch_len().max(inverse.get_scratch_len())];
    let [mut output, input] = [recording, excitation].try_map(|series| {
        response.iter_mut().set_from(series.samples.iter().copied().chain(iter::repeat(0.0)));
        let mut spectrum = forward.make_output_vec();
        forward.process_with_scratch(&mut response, &mut spectrum, &mut scratch).map(|()| spectrum)
    })?;
    let peak = input.iter().map(|value| value.norm()).fold(0.0, f64::max);
    (peak > 0.0).ok_or(SpectraError::Silent)?;
    iter::zip(&mut output, input).enumerate().try_for_each(|(bin, (recorded, excited))| {
        let excited = excited.unscale(peak);
        let power = excited.norm_sqr() + regularization;
        (power > 0.0).ok_or_else(|| SpectraError::Power { frequency: *rate * (bin as f64 / size as f64) })?;
        *recorded = (recorded.unscale(peak).unscale(size as f64) * excited.conj()).unscale(power);
        Ok::<_, SpectraError>(())
    })?;
    inverse.process_with_scratch(&mut output, &mut response, &mut scratch)?;
    response.rotate_left(samples);
    Ok(Lagged { lag: -((taps - 1) as f64) / *rate, series: Series { rate, samples: Samples::try_new(Array1::from_vec(response))? } })
}
