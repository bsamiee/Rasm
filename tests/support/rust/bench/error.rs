use core::num::TryFromIntError;
use std::io;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum AllocationDrift {
    #[display("released pre-existing allocation baseline")]
    BaselineReleased,
    #[display("retained live memory after measurement")]
    Retained,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum BenchError {
    #[error("an allocation measurement is already active")]
    AllocationScopeActive,
    #[error("workload {kind}: {bytes} bytes")]
    AllocationDrift { kind: AllocationDrift, bytes: usize },
    #[error("steady-state workload allocated {allocs} blocks ({bytes} bytes), including {reallocs} reallocations")]
    SteadyStateAllocation { allocs: usize, bytes: usize, reallocs: usize },
    #[error("correctness digest mismatch: expected {expected:016x}, got {actual:016x}")]
    DigestMismatch { expected: u64, actual: u64 },
    #[error("process-wide hardware counters are unavailable on this platform")]
    UnsupportedCounters,
    #[error("process identifier does not fit i32")]
    ProcessId(#[from] TryFromIntError),
    #[error("unable to read Darwin process resource usage: {0}")]
    Rusage(String),
    #[error("process hardware counters did not advance monotonically")]
    CounterRegression,
    #[error("process hardware counters are unavailable or returned zero")]
    CounterUnavailable,
    #[error("benchmark name and sample series must be nonempty")]
    EmptyReport,
    #[error("benchmark report contains duplicate names or mixed measurement profiles")]
    InvalidReport,
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}
