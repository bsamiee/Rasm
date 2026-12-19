#![feature(control_flow_into_value, mut_restriction, try_blocks_heterogeneous)]

pub mod densities;
mod errors;
#[cfg(feature = "inverse")]
pub mod inverse;
mod network;
pub mod relaxation;

pub use errors::{FormError, Input};
pub use network::{Form, Network, Node};
