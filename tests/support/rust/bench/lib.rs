#![feature(current_thread_id, default_field_values, integer_casts, thread_id_value)]
#![cfg_attr(target_os = "linux", feature(array_try_map))]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod alloc;
mod allocation;
mod case;
mod counters;
mod decode;
mod digest;
mod error;
mod instructions;
mod paired;
mod qos;
mod report;
mod timing;

#[cfg(target_os = "linux")]
mod perf;
#[cfg(target_os = "macos")]
mod rusage;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use alloc::alloc;

pub use allocation::{CountingAlloc, Reallocation, Tally};
pub use case::{Allocation, Case, Held, Id, Pairing, Refuse, Refused, Size, Threads};
pub use counters::counters;
pub use criterion::Throughput;
pub use decode::decoded;
pub use digest::digest;
pub use error::{BenchError, must};
pub use paired::paired;
#[cfg(target_os = "linux")]
use perf::Counters;
#[cfg(target_os = "macos")]
use rusage::Counters;
pub use timing::timing;
