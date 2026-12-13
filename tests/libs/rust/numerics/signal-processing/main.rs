#![feature(default_field_values, integer_casts)]

use core::iter;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use ndarray::Array1;
use num_complex::Complex;
use rasm_signal_processing::{Band, Rate, Samples, Series, SpectraError};
use uom::si::f64::Frequency;
use uom::si::frequency::hertz;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn rate(hz: f64) -> Result<Rate, SpectraError> { Rate::try_new(Frequency::new::<hertz>(hz)) }

fn series(hz: f64, samples: impl IntoIterator<Item = f64>) -> Result<Series, SpectraError> { Ok(Series { rate: rate(hz)?, samples: Samples::try_new(Array1::from_iter(samples))? }) }

fn band(low: f64, high: f64) -> Result<Band, SpectraError> { Band::try_new(RangeInclusive { start: Frequency::new::<hertz>(low), last: Frequency::new::<hertz>(high) }) }

#[track_caller]
fn close(actual: impl IntoIterator<Item = f64>, expected: impl IntoIterator<Item = f64>, epsilon: f64) {
    let (actual, expected): (Vec<_>, Vec<_>) = (actual.into_iter().collect(), expected.into_iter().collect());
    assert_eq!(actual.len(), expected.len(), "sample count");
    iter::zip(actual, expected).for_each(|(got, want)| assert_abs_diff_eq!(got, want, epsilon = epsilon));
}

#[track_caller]
fn complex_close(actual: impl IntoIterator<Item = Complex<f64>>, expected: impl IntoIterator<Item = Complex<f64>>, epsilon: f64) {
    let (actual, expected): (Vec<_>, Vec<_>) = (actual.into_iter().collect(), expected.into_iter().collect());
    assert_eq!(actual.len(), expected.len(), "bin count");
    iter::zip(actual, expected).for_each(|(got, want)| {
        assert_abs_diff_eq!(got.re, want.re, epsilon = epsilon);
        assert_abs_diff_eq!(got.im, want.im, epsilon = epsilon);
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod convolution;
mod decay;
mod filters;
mod power;
mod transforms;
