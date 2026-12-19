#![feature(array_try_map, control_flow_into_value, default_field_values, deref_patterns, float_conversions, impl_restriction, integer_casts, once_cell_try)]

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod domain;
mod errors;
mod evaluation;
pub mod expressions;
mod jit;
pub mod meshing;
pub mod projection;
pub mod sampling;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use domain::Domain;
pub use errors::ImplicitError;
pub use evaluation::Evaluation;
pub use jit::{Field, Shape};
