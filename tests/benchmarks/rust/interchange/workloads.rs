use rasm_bench::Case;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod bcf;
mod dwg;
mod ifc;

pub(crate) fn cases() -> impl Iterator<Item = Case> { bcf::cases().chain(dwg::cases()).chain(ifc::cases()) }
