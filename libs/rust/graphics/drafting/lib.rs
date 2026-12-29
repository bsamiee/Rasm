#![feature(array_try_map, cmp_minmax, default_field_values, float_conversions, integer_casts, mut_restriction)]

// --- [MODULES] -------------------------------------------------------------------------

mod annotations;
pub mod dimensions;
pub mod errors;
mod graphics;
pub mod leaders;
pub mod legends;
pub mod marks;
pub mod notation;
mod paths;
pub mod sheets;
pub mod symbols;
pub mod tables;
pub mod terminators;
pub mod text;
pub mod tolerances;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use annotations::{Annotation, Content, Drawing, Style, draw};
pub use errors::DraftingError;
pub use graphics::Graphics;
