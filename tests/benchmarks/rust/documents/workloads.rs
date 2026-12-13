use rasm_bench::Case;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod pdf;
mod typst;
mod workbooks;

pub(crate) fn cases() -> impl Iterator<Item = Case> { pdf::cases().chain(typst::cases()).chain(workbooks::cases()) }
