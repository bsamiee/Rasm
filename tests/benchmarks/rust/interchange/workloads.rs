use rasm_bench::Case;

// --- [MODULES] -------------------------------------------------------------------------

mod bcf;
mod dwg;
mod ifc;

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> { bcf::cases().chain(dwg::cases()).chain(ifc::cases()) }
