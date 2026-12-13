use rasm_bench::Case;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod http;

pub(crate) fn cases() -> impl Iterator<Item = Case> { http::cases() }
