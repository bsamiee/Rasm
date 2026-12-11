use dhat::{HeapStats, Profiler};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn measure_heap<T>(operation: impl FnOnce() -> T) -> (T, HeapStats) {
    let _profiler = Profiler::builder().testing().build();
    let result = operation();
    (result, HeapStats::get())
}
