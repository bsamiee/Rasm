#![feature(default_field_values, error_reporter, iter_intersperse, nonpoison_mutex, sync_nonpoison)]

use rasm_bench::Case;

// --- [MODULES] -------------------------------------------------------------------------

mod pdf;
mod typst;
mod workbooks;

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn cases() -> impl Iterator<Item = Case> { pdf::cases().chain(typst::cases()).chain(workbooks::cases()) }
