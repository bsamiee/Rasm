use rasm_bench::Case;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod process;
mod telemetry;

pub(crate) fn cases() -> impl Iterator<Item = Case> { telemetry::cases().chain(process::cases()) }
