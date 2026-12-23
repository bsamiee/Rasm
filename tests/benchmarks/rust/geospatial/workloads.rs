use rasm_bench::Case;

// --- [MODULES] -------------------------------------------------------------------------

mod site;
mod solar;
mod weather;

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> { site::cases().chain(solar::cases()).chain(weather::cases()) }
