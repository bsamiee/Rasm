use std::io;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum BenchError {
    #[error("an allocation measurement is already active")]
    AllocationScopeActive,
    #[error("the workload released {bytes} bytes of its pre-existing allocation baseline")]
    AllocationBaselineChanged { bytes: usize },
    #[error("steady-state workload allocated {allocs} blocks ({bytes} bytes), including {reallocs} reallocations")]
    SteadyStateAllocation { allocs: usize, bytes: usize, reallocs: usize },
    #[error("workload retained {bytes} bytes after measurement")]
    RetainedAllocation { bytes: usize },
    #[error("correctness digest mismatch: expected {expected:016x}, got {actual:016x}")]
    DigestMismatch { expected: u64, actual: u64 },
    #[error("process-wide hardware counters are unavailable on this platform")]
    UnsupportedCounters,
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
