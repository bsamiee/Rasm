#![feature(f128, float_conversions)]
#![cfg_attr(feature = "conic", feature(mut_restriction))]
#![cfg_attr(any(feature = "conic", feature = "nonlinear"), feature(default_field_values, try_blocks, try_blocks_heterogeneous))]

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "conic")]
pub mod conic;
mod errors;
#[cfg(feature = "linear")]
pub mod linear;
#[cfg(feature = "nonlinear")]
pub mod nonlinear;
pub mod pareto;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::{Input, OptimizeError};
