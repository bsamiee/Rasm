#![feature(array_try_map, default_field_values, integer_casts)]

use core::fmt::Debug;
use core::iter;
use core::range::RangeInclusive;

use approx::AbsDiffEq;
use ndarray::Array1;
use rasm_signal_processing::{Band, Rate, Samples, Series, SpectraError};
use uom::si::f64::Frequency;
use uom::si::frequency::hertz;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn rate(hz: f64) -> Result<Rate, SpectraError> { Rate::try_new(Frequency::new::<hertz>(hz)) }

fn series(hz: f64, samples: impl IntoIterator<Item = f64>) -> Result<Series, SpectraError> { Ok(Series { rate: rate(hz)?, samples: Samples::try_new(Array1::from_iter(samples))? }) }

fn band(low: f64, high: f64) -> Result<Band, SpectraError> { Band::try_new(RangeInclusive { start: Frequency::new::<hertz>(low), last: Frequency::new::<hertz>(high) }) }

#[track_caller]
fn close<T>(actual: impl IntoIterator<Item = T, IntoIter: ExactSizeIterator>, expected: impl IntoIterator<Item = T, IntoIter: ExactSizeIterator>, epsilon: f64)
where T: AbsDiffEq<Epsilon = f64> + Debug {
    let (actual, expected) = (actual.into_iter(), expected.into_iter());
    assert_eq!(actual.len(), expected.len(), "value count");
    let mismatch = iter::zip(actual, expected).enumerate().find(|(_, (got, want))| !got.abs_diff_eq(want, epsilon));
    assert_eq!(mismatch, None, "(index, (actual, expected)) exceeds epsilon {epsilon}");
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod convolution;
mod decay;
mod filters;
mod power;
mod transforms;
