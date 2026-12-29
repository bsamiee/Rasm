#![feature(array_try_map, cmp_minmax, f128, float_conversions, integer_casts, mut_restriction)]

// --- [MODULES] -------------------------------------------------------------------------

pub mod calibration;
pub mod descriptive;
mod domains;
pub mod errors;
pub mod inference;
pub mod sampling;
pub mod sensitivity;
pub mod sketches;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use domains::{Bounds, BoundsError, OpenUnitInterval, OpenUnitIntervalError};
pub use errors::StatsError;
