use rasm_bench::Case;

// --- [MODULES] -------------------------------------------------------------------------

mod pdf;
mod typst;
mod workbooks;

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> { pdf::cases().chain(typst::cases()).chain(workbooks::cases()) }
