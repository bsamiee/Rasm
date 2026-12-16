use core::fmt::Display;
use std::io;

use itertools::Itertools as _;
use nonempty_collections::NEVec;

use crate::{Allocation, Id, Refused, Tally};

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[error(transparent)]
pub struct BenchError(Box<Fault>);

impl From<Fault> for BenchError {
    fn from(value: Fault) -> Self { Self(Box::new(value)) }
}

impl From<io::Error> for BenchError {
    fn from(value: io::Error) -> Self { Fault::Io(value).into() }
}

impl From<NEVec<BenchError>> for BenchError {
    fn from(refusals: NEVec<BenchError>) -> Self { Fault::Cases { refusals }.into() }
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum Fault {
    #[error("{id} {reason}")]
    Case { id: Id, reason: InvalidCase },
    #[error("{id}: {refusal}")]
    Refused { id: Id, refusal: Refused },
    #[error("{id} met a host I/O failure")]
    Host { id: Id, source: io::Error },
    #[error("{} refusals across the selected cases:\n{}", refusals.len(), refusals.iter().format("\n"))]
    Cases { refusals: NEVec<BenchError> },
    #[error("{id} digest {actual:016x} differs from its first call's {expected:016x}")]
    Digest { id: Id, expected: u64, actual: u64 },
    #[error("{id} breaks its {allocation} rule with {} blocks, {} bytes, {} reallocations, and {} retained bytes", tally.alloc_count, tally.alloc_bytes, tally.realloc_count, tally.live_bytes)]
    Allocation { id: Id, allocation: Allocation, tally: Tally },
    #[cfg(target_os = "linux")]
    #[error("{id} counters ran {running_ns} of {enabled_ns} enabled nanoseconds, so the kernel multiplexed them")]
    Multiplexed { id: Id, running_ns: u128, enabled_ns: u128 },
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    #[error("process hardware counters are unavailable on this platform")]
    CounterUnsupported,
    #[error("{id} sample is not a numeric record")]
    Sample { id: Id, source: serde_path_to_error::Error<serde_json::Error> },
    #[error("no case matches filter {filter}")]
    Unmatched { filter: String },
    #[error(transparent)]
    Io(io::Error),
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum InvalidCase {
    #[error("is declared twice, and Criterion would merge both histories under it")]
    Repeated,
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[error("read process hardware counters that stood still or ran backwards")]
    CounterUnavailable,
}

impl Fault {
    pub(crate) fn host(id: Id) -> impl FnOnce(io::Error) -> Self { move |source| Self::Host { id, source } }
}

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
