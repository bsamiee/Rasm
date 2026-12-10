use core::sync::atomic::AtomicBool;

use dhat::{HeapStats, Profiler};

use crate::BenchError;
use crate::allocation::AllocationScope;

// --- [CONSTANTS] -----------------------------------------------------------------------

static ACTIVE: AtomicBool = AtomicBool::new(false);

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn measure_heap<T>(operation: impl FnOnce() -> T) -> Result<(T, HeapStats), BenchError> {
    let _scope = AllocationScope::begin(&ACTIVE)?;
    let _profiler = Profiler::builder().testing().build();
    let result = operation();
    Ok((result, HeapStats::get()))
}
