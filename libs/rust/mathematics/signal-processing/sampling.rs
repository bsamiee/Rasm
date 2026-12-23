use core::range::RangeInclusive;

use ndarray::Array1;
use uom::si::f64::{Frequency, Time};

use crate::SpectraError;

// --- [TYPES] ---------------------------------------------------------------------------

#[nutype::nutype(
    validate(with = |&rate: &Frequency| -> Result<(), SpectraError> { (rate.is_normal() && rate.is_sign_positive()).ok_or(SpectraError::Rate { rate }) }, error = SpectraError),
    derive(Debug, Clone, Copy, PartialEq, Deref)
)]
pub struct Rate(Frequency);

impl Rate {
    pub(super) fn matched(self, other: Self) -> Result<Self, SpectraError> { (self == other).then_some(self).ok_or(SpectraError::Rates { rates: [self, other] }) }

    pub(super) fn cycles(self, frequency: Frequency) -> f64 {
        let (frequency, rate) = (frequency.value, self.into_inner().value);
        frequency.abs().rem_euclid(rate).copysign(frequency) / rate
    }
}

#[nutype::nutype(
    validate(
        with = |samples: &Array1<f64>| -> Result<(), SpectraError> {
            samples.iter().position(|sample| !sample.is_finite()).map_or_else(|| (!samples.is_empty()).ok_or(SpectraError::Empty), |index| Err(SpectraError::Sample { index }))
        },
        error = SpectraError
    ),
    derive(Debug, Clone, PartialEq, Deref)
)]
pub struct Samples(Array1<f64>);

impl Samples {
    pub(super) fn peak(&self) -> f64 { self.iter().map(|sample| sample.abs()).fold(0.0, f64::max) }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Series {
    pub rate: Rate,
    pub samples: Samples,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Lagged {
    pub lag: Time,
    pub series: Series,
}

#[nutype::nutype(
    validate(
        with = |&band: &RangeInclusive<Frequency>| -> Result<(), SpectraError> {
            (band.start.is_finite() && band.last.is_finite() && band.start < band.last).ok_or(SpectraError::Band { band })
        },
        error = SpectraError
    ),
    derive(Debug, Clone, Copy, PartialEq, Deref)
)]
pub struct Band(RangeInclusive<Frequency>);
