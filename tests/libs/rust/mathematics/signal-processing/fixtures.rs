use core::fmt::Debug;
use core::iter;
use core::range::RangeInclusive;

use approx::AbsDiffEq;
use rasm_signal_processing::{Band, Rate, Samples, Series, SpectraError};
use uom::si::f64::Frequency;
use uom::si::frequency::hertz;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
pub(super) fn close<T>(actual: impl IntoIterator<Item = T, IntoIter: ExactSizeIterator>, expected: impl IntoIterator<Item = T, IntoIter: ExactSizeIterator>, epsilon: f64)
where T: AbsDiffEq<Epsilon = f64> + Debug {
    let (actual, expected) = (actual.into_iter(), expected.into_iter());
    assert_eq!(actual.len(), expected.len(), "value count");
    let mismatch = iter::zip(actual, expected).enumerate().find(|(_, (received, expected))| !received.abs_diff_eq(expected, epsilon));
    assert_eq!(mismatch, None, "(index, (actual, expected)) exceeds epsilon {epsilon}");
}

// --- [FIXTURES] ------------------------------------------------------------------------

pub(super) fn band(low: f64, high: f64) -> Result<Band, SpectraError> {
    let [start, last] = [low, high].map(Frequency::new::<hertz>);
    Band::try_new(RangeInclusive { start, last })
}

pub(super) fn rate(hz: f64) -> Result<Rate, SpectraError> { Rate::try_new(Frequency::new::<hertz>(hz)) }

pub(super) fn series(hz: f64, samples: impl IntoIterator<Item = f64>) -> Result<Series, SpectraError> { Ok(Series { rate: rate(hz)?, samples: Samples::try_new(samples.into_iter().collect())? }) }
