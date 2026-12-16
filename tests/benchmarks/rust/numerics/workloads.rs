use core::borrow::Borrow;
use core::iter;

use rasm_bench::{Case, Refused};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn near_each(actual: impl IntoIterator<Item: Borrow<f64>>, expected: impl IntoIterator<Item: Borrow<f64>>, tolerance: f64, fact: &'static str) -> Result<(), Refused> {
    iter::zip(actual, expected).try_for_each(|(actual, expected)| Refused::near(*actual.borrow(), *expected.borrow(), tolerance, fact))
}

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    dynamic_simulation::cases().chain(numerical_analysis::cases()).chain(optimization::cases()).chain(regression::cases()).chain(signal_processing::cases()).chain(stats::cases())
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod dynamic_simulation;
mod numerical_analysis;
mod optimization;
mod regression;
mod signal_processing;
mod stats;
