#![feature(f128, float_conversions, integer_casts, mut_restriction)]

pub mod calibration;
pub mod descriptive;
mod domains;
pub mod errors;
pub mod inference;
pub mod sampling;
pub mod sensitivity;
pub mod sketches;

pub use domains::{Bounds, BoundsError, OpenUnitInterval, OpenUnitIntervalError};
pub use errors::StatsError;
