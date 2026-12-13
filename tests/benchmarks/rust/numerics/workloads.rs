use core::fmt::Display;

use itertools::Itertools as _;
use nonempty_collections::NEVec;
use rasm_bench::{Case, Refused};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn refused<E>(errors: &NEVec<E>) -> Refused
where E: Display {
    Refused::from(errors.iter().join("; "))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod dynamic_simulation;
mod numerical_analysis;
mod optimization;
mod regression;
mod signal_processing;
mod stats;

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    dynamic_simulation::cases().chain(numerical_analysis::cases()).chain(optimization::cases()).chain(regression::cases()).chain(signal_processing::cases()).chain(stats::cases())
}
