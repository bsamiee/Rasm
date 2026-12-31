#![cfg_attr(feature = "allocation", feature(allocator_ext))]
#![cfg_attr(any(feature = "allocation", all(unix, feature = "process")), feature(integer_casts))]

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "allocation")]
mod allocation;

pub mod fixtures;
#[cfg(feature = "process")]
pub mod process;
#[cfg(feature = "scope")]
pub mod scope;

// --- [EXPORTS] -------------------------------------------------------------------------

#[cfg(feature = "allocation")]
pub use allocation::{CountingAlloc, Reallocation, Tally};
