use core::borrow::Borrow;

use itertools::{EitherOrBoth, Itertools as _};
use rasm_bench::{Case, Refused};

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
    actual.into_iter().zip_longest(expected).try_for_each(|pair| match pair {
        EitherOrBoth::Both(found, wanted) => Refused::near(*found.borrow(), *wanted.borrow(), tolerance(*wanted.borrow()), fact),
        EitherOrBoth::Left(_) | EitherOrBoth::Right(_) => Err(Refused::from(fact)),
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
