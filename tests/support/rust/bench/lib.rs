use core::fmt::Display;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod allocation;
mod error;
mod fixtures;
mod heap;
mod measurement;
mod qos;
mod report;
mod rusage;

#[track_caller]
#[expect(clippy::panic, reason = "An infallible benchmark entry or Criterion callback must fail the process on a rejected measurement")]
pub fn must<T, E>(result: Result<T, E>) -> T
where E: Display {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error}"),
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use allocation::{AllocationStats, CountingAlloc, NeverGrowInPlaceAlloc};
pub use dhat::{Alloc as DhatAlloc, HeapStats};
pub use error::BenchError;
pub use fixtures::{SeededRng, assert_digest, digest_chunks};
pub use heap::measure_heap;
pub use measurement::InstructionMeasurement;
pub use qos::request_interactive_qos;
pub use report::{NativeOptions, NativeReport};
pub use rusage::{CounterSample, RusageCounters};
pub use xxhash_rust::xxh3::{Xxh3, Xxh3Default, xxh3_64 as digest};
