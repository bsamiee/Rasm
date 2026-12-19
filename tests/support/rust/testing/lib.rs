#![feature(allocator_ext, integer_casts)]

mod allocation;
pub mod fixtures;
pub mod process;
pub mod scope;

pub use allocation::{CountingAlloc, Reallocation, Tally};
