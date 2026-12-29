#![feature(default_field_values, type_changing_struct_update)]

use rasm_bench::Case;

// --- [MODULES] -------------------------------------------------------------------------

mod bcf;
mod dwg;
mod ifc;

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn cases() -> impl Iterator<Item = Case> { bcf::cases().chain(dwg::cases()).chain(ifc::cases()) }
