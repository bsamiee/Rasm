#![feature(array_try_map, control_flow_into_value, default_field_values, deref_patterns, float_conversions, mut_restriction)]

// --- [MODULES] -------------------------------------------------------------------------

pub mod convolution;
pub mod decay;
mod errors;
pub mod filters;
pub mod power;
mod sampling;
pub mod transforms;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::SpectraError;
pub use sampling::{Band, Lagged, Rate, Samples, Series};
