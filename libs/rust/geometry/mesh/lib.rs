#![feature(default_field_values, float_conversions, integer_casts, mut_restriction, vec_into_chunks)]

pub mod csg;
mod errors;
pub mod measures;
pub mod reduction;
pub mod refinement;
pub mod sections;
mod solid;

pub use errors::{Defect, MeshError, Operation};
pub use solid::{Extrusion, Import, Solid, Source, Taper, TaperError};
