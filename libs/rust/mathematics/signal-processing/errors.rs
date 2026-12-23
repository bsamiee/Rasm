use core::fmt;
use core::num::NonZero;
use core::range::RangeInclusive;

use biquad::Errors;
use uom::fmt::DisplayStyle::Abbreviation;
use uom::si::f64::{Frequency, Time};
use uom::si::frequency::hertz;
use uom::si::time::second;

use crate::Rate;
use crate::decay::Lundeby;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum SpectraError {
    #[error(transparent)]
    Fft(#[from] realfft::FftError),

    #[error("series holds no sample")]
    Empty,
    #[error("sample {index} is not finite")]
    Sample { index: usize },
    #[error("sample rate {} falls outside the supported range", rate.into_format_args(hertz, Abbreviation))]
    Rate { rate: Frequency },
    #[error("band endpoints {} and {} must be finite and increasing", band.start.into_format_args(hertz, Abbreviation), band.last.into_format_args(hertz, Abbreviation))]
    Band { band: RangeInclusive<Frequency> },
    #[error("series at {} and {} differ in sample rate", rates[0].into_format_args(hertz, Abbreviation), rates[1].into_format_args(hertz, Abbreviation))]
    Rates { rates: [Rate; 2] },

    #[error("axis {axis} lies outside an array of {dimensions} dimensions")]
    Axis { axis: usize, dimensions: usize },
    #[error("axis {axis} holds the half spectrum and takes no complex transform")]
    Half { axis: usize },
    #[error("axis {axis} holds {found} bins where the signal length needs {expected}")]
    Bins { axis: usize, expected: usize, found: usize },

    #[error("a segment of {segment} samples padded by {padding} estimates no power over {samples} samples")]
    Segment { segment: NonZero<usize>, padding: usize, samples: usize },
    #[error("series holds no power at {}", frequency.into_format_args(hertz, Abbreviation))]
    Power { frequency: Frequency },

    #[error("padding of {} and {} samples around {samples} samples fits no {taps}-tap kernel or reaches past its border", sides[0], sides[1])]
    Boundary { sides: [usize; 2], samples: usize, taps: usize },
    #[error("stride of zero samples takes no output")]
    Stride,
    #[error("regularization {regularization} is negative or not finite")]
    Regularization { regularization: f64 },

    #[error("stage {stage}: {}", fmt::from_fn(|formatter| match (refusal, f0.into_format_args(hertz, Abbreviation)) {
        (Errors::OutsideNyquist, f0) => write!(formatter, "{f0} lies at or above the Nyquist frequency of a {} sample rate", rate.into_format_args(hertz, Abbreviation)),
        (Errors::NegativeFrequency, f0) => write!(formatter, "{f0} is no positive frequency"),
        (Errors::NegativeQ, f0) => write!(formatter, "Q at {f0} is not positive"),
    }))]
    Filter { stage: usize, f0: Frequency, rate: Rate, refusal: Errors },
    #[error("stage {stage} designs a section at {} whose coefficients are not finite", f0.into_format_args(hertz, Abbreviation))]
    Section { stage: usize, f0: Frequency },

    #[error("series holds no energy")]
    Silent,
    #[error("noise truncation requires a positive finite interval, range, and drop, got {}, {} dB, and {} dB", lundeby.interval.into_format_args(second, Abbreviation), lundeby.range, lundeby.drop)]
    Lundeby { lundeby: Lundeby },
    #[error("noise truncation finds no decay above the noise floor at iteration {iteration}")]
    Truncation { iteration: usize },
    #[error("the split at {} requires a finite non-negative time and energy in the requested windows", early.into_format_args(second, Abbreviation))]
    Split { early: Time },
}
