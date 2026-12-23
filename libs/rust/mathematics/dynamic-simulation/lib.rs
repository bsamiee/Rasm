#![feature(mut_restriction)]
#![cfg_attr(feature = "fmu", feature(array_try_map, float_conversions, macro_metavar_expr_concat))]
#![cfg_attr(feature = "ode", feature(once_cell_try, option_get_or_try_insert_with))]
#![cfg_attr(any(feature = "fmu", feature = "ode"), feature(try_blocks))]

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "fmu")]
pub mod cosimulation;
mod errors;
#[cfg(feature = "ode")]
pub mod lumped;
#[cfg(any(feature = "fmu", feature = "ode"))]
pub mod master;
#[cfg(feature = "ode")]
pub mod ode;
pub mod ports;
mod trajectory;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::DynamicsError;
pub use trajectory::{Grid, Stop, Trajectory};
