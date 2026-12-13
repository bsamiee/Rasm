use core::fmt::Display;

use itertools::Itertools as _;
use rasm_bench::Case;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> { bcf::cases().chain(dwg::cases()).chain(ifc::cases()) }

pub(crate) fn joined<E>(errors: impl IntoIterator<Item = E>) -> String
where E: Display {
    errors.into_iter().join("; ")
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod bcf;
mod dwg;
mod ifc;
