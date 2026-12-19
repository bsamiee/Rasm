use core::alloc::Layout;
use core::iter;
use core::num::NonZero;

use itertools::Itertools as _;
use ndarray::Array1;
use ndarray_conv::{BorderType, ConvExt as _, ConvFFTExt as _, ConvMode, Error, PaddingMode, ReverseKernel as _};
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
    let (sides @ [front, back], stride) = match mode {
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
    let refused = || SpectraError::Boundary { sides, samples, taps };
    let extends = iter::zip(borders, sides).all(|(border, side)| match border {
        BorderType::Zeros | BorderType::Const(_) | BorderType::Replicate => true,
        BorderType::Reflect => side < samples,
        BorderType::Circular => side <= samples,
    });
    let padded = samples.checked_add(front).and_then(|padded| padded.checked_add(back)).filter(|&padded| extends && padded >= taps).ok_or_else(refused)?;
    let windows = padded - taps + 1;
    let step = stride.get().min(windows);
    let rate = Rate::try_new(*sampling / stride.get() as f64)?;
    let (oriented, reach) = match product {
        Product::Convolution => (kernel.samples.reverse(), taps - 1),
        Product::Correlation => (kernel.samples.no_reverse(), 0),
    };
    let lag = reach.checked_signed_diff(front).ok_or_else(refused)? as f64 / *sampling;
    let stencil = ConvMode::Explicit { padding: [sides], strides: [step] };
    let transform = padded.checked_next_power_of_two().filter(|&size| Layout::array::<f64>(size).is_ok());
    let output = match transform {
        Some(size) if windows.div_ceil(step) > (size / taps).saturating_mul(size.ilog2() as usize) => data.samples.conv_fft_par(oriented, stencil, padding).map(|output| match output.len() {
            retained if retained <= size / 2 => output.view().to_owned(),
            _ => output,
        }),
        _ => {
            Layout::array::<f64>(padded).map_err(|_| refused())?;
            data.samples.conv(oriented, stencil, padding)
        }
    }
    .map_err(|source| match source {
        Error::MismatchShape(..) => refused(),
        Error::DataShape(_) | Error::KernelShape(_) => SpectraError::Empty,
    })?;
    Ok(Lagged { lag, series: Series { rate, samples: Samples::try_new(output)? } })
}

pub fn deconvolve(recording: &Series, excitation: &Series, regularization: f64) -> Result<Lagged, SpectraError> {
    let (samples, taps) = (recording.samples.len(), excitation.samples.len());
    let rate = recording.rate.matched(excitation.rate)?;
    (regularization.is_finite() && regularization >= 0.0).ok_or(SpectraError::Regularization { regularization })?;
    let [recorded_peak, excited_peak] = [recording, excitation].map(|series| series.samples.peak());
    (excited_peak > 0.0).ok_or(SpectraError::Silent)?;
    let size = samples.checked_add(taps - 1).filter(|&size| Layout::array::<f64>(size).is_ok()).ok_or(SpectraError::Boundary { sides: [taps - 1, 0], samples, taps })?;
    let mut planner = RealFftPlanner::new();
    let forward = planner.plan_fft_forward(size);
    let inverse = planner.plan_fft_inverse(size);
    let mut response = forward.make_input_vec();
    let mut scratch = vec![Complex::ZERO; forward.get_scratch_len().max(inverse.get_scratch_len())];
    let [mut output, input] = [(recording, recorded_peak), (excitation, excited_peak)].try_map(|(series, peak)| {
        let divisor = match peak {
            0.0 => 1.0,
            peak => peak,
        };
        response.iter_mut().set_from(series.samples.iter().map(|sample| sample / divisor).chain(iter::repeat(0.0)));
        let mut spectrum = forward.make_output_vec();
        forward.process_with_scratch(&mut response, &mut spectrum, &mut scratch).map(|()| spectrum)
    })?;
    let peak = input.iter().map(|value| value.norm()).fold(0.0, f64::max);
    iter::zip(&mut output, input).enumerate().try_for_each(|(bin, (recorded, excited))| {
        let excited = excited.unscale(peak);
        let magnitude = excited.norm();
        match (magnitude, regularization) {
            (0.0, 0.0) => Err(SpectraError::Power { frequency: *rate * (bin as f64 / size as f64) }),
            (0.0, _) => Ok(Complex::ZERO),
            (_, penalty) => {
                let projection = recorded.unscale(peak * size as f64) * excited.unscale(magnitude).conj();
                Ok(match penalty {
                    0.0 => projection.unscale(magnitude),
                    _ => projection * (magnitude / magnitude.mul_add(magnitude, penalty)),
                })
            }
        }
        .map(|value| *recorded = value)
    })?;
    inverse.process_with_scratch(&mut output, &mut response, &mut scratch)?;
    response.rotate_right(taps - 1);
    let scale = recorded_peak / excited_peak;
    response.iter_mut().for_each(|value| {
        *value = match scale {
            scale if scale.is_normal() || recorded_peak == 0.0 => *value * scale,
            _ if scale.is_infinite() => (*value * recorded_peak) / excited_peak,
            _ => (*value / excited_peak) * recorded_peak,
        }
    });
    Ok(Lagged { lag: -((taps - 1) as f64) / *rate, series: Series { rate, samples: Samples::try_new(Array1::from_vec(response))? } })
}
