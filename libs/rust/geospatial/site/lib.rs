#![feature(float_conversions, mut_restriction, try_find)]
#![cfg_attr(feature = "solar", feature(const_trait_impl, iter_array_chunks, nonzero_strict_ops))]

// --- [MODULES] -------------------------------------------------------------------------

pub mod boundary;
pub mod crs;
pub mod errors;
pub mod frame;
mod location;
#[cfg(feature = "solar")]
pub mod solar;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::SiteError;
pub use location::{Elevation, ElevationError, Place, Position};
