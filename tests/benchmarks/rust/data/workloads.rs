use rasm_bench::Case;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod arrow;

pub(crate) fn cases() -> impl Iterator<Item = Case> { arrow::cases() }
