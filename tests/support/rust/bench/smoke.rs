use std::time::Instant;

use serde::Serialize;

use crate::{BenchError, Case, report};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Serialize)]
struct Wall {
    wall_ns: u64,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn smoke(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    report::sampled(
        1,
        |_, held| {
            let started = Instant::now();
            held.call();
            let wall_ns = started.elapsed().as_nanos().strict_cast::<u64>();
            held.verify().map(|()| Wall { wall_ns })
        },
        cases,
    )
}
