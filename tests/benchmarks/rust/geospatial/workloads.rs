use rasm_bench::Case;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> { site::cases().chain(solar_geometry::cases()).chain(weather::cases()) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod site;
mod solar_geometry;
mod weather;
