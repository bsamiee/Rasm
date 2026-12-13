use rasm_bench::Case;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
