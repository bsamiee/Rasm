#![feature(current_thread_id, default_field_values, thread_id_value)]
#![cfg_attr(target_os = "linux", feature(array_try_map))]

use core::fmt::Display;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
#[expect(clippy::panic, reason = "A benchmark entry or a harness callback typed as infallible fails the process on a refused measurement")]
pub fn must<T, E>(result: Result<T, E>) -> T
where E: Display {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error}"),
    }
}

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

cfg_select! {
    target_os = "macos" => {
        mod rusage;
        use rusage::Counters;
    }
    target_os = "linux" => {
        mod perf;
        use perf::Counters;
    }
    _ => {}
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use alloc::alloc;

pub use allocation::{CountingAlloc, Reallocation, Tally};
pub use case::{Allocation, Case, Held, Id, Pairing, Refuse, Refused, Size, Threads};
pub use counters::counters;
pub use criterion::Throughput;
pub use decode::decoded;
pub use digest::digest;
pub use error::BenchError;
pub use paired::paired;
pub use timing::timing;
