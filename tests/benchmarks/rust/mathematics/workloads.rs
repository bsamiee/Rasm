use core::borrow::Borrow;

use itertools::Itertools as _;
use rasm_bench::{Case, Refuse as _, Refused};

// --- [MODULES] -------------------------------------------------------------------------

mod dependencies;
mod dynamic_simulation;
mod layout;
mod networks;
mod numerical_analysis;
mod optimization;
mod regression;
mod signal_processing;
mod stats;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn near_each(actual: impl IntoIterator<Item: Borrow<f64>>, expected: impl IntoIterator<Item: Borrow<f64>>, tolerance: impl Fn(f64) -> f64, fact: &'static str) -> Result<(), Refused> {
    actual.into_iter().zip_longest(expected).try_for_each(|pair| {
        let (found, wanted) = pair.both().or_refuse(fact)?;
        let wanted = *wanted.borrow();
        Refused::near(*found.borrow(), wanted, tolerance(wanted), fact)
    })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    dependencies::cases()
        .chain(layout::cases())
        .chain(networks::cases())
        .chain(dynamic_simulation::cases())
        .chain(numerical_analysis::cases())
        .chain(optimization::cases())
        .chain(regression::cases())
        .chain(signal_processing::cases())
        .chain(stats::cases())
}
