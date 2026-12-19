#![feature(mut_restriction)]

pub mod densities;
mod errors;
#[cfg(feature = "inverse")]
pub mod inverse;
mod network;
pub mod relaxation;

pub use errors::{FormError, Input};
pub use network::{Form, Network, Node};
