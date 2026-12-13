use core::fmt::Display;

use itertools::Itertools as _;
use rasm_bench::Case;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> { site::cases().chain(solar_geometry::cases()).chain(weather::cases()) }

pub(crate) fn joined<E>(errors: impl IntoIterator<Item = E>) -> String
where E: Display {
    errors.into_iter().join("; ")
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod site;
mod solar_geometry;
mod weather;
