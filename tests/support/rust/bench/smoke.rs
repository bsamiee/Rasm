use criterion::measurement::{Measurement as _, WallTime};

use crate::{BenchError, Case, report};

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn smoke(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    report::sampled(
        1,
        |_, held| {
            let started = WallTime.start();
            held.call();
            Ok([("wall_ns", WallTime.end(started).as_nanos().strict_cast::<u64>())])
        },
        cases,
    )
}
