#![feature(mut_restriction)]

// --- [MODULES] -------------------------------------------------------------------------

pub mod densities;
mod errors;
#[cfg(feature = "inverse")]
pub mod inverse;
mod network;
pub mod relaxation;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::{FormError, Input};
pub use network::{Form, Network, Node};
