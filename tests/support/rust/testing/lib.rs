#![feature(allocator_ext, integer_casts)]

// --- [MODULES] -------------------------------------------------------------------------

mod allocation;
pub mod fixtures;
pub mod process;
pub mod scope;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use allocation::{CountingAlloc, Reallocation, Tally};
