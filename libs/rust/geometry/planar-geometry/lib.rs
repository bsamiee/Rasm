#![feature(cmp_minmax, min_adt_const_params, mut_restriction)]

// --- [MODULES] -------------------------------------------------------------------------

mod errors;
pub mod offsets;
pub mod paths;
mod regions;
pub mod tessellation;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::{Defect, PlanarError};
pub use regions::Region;
