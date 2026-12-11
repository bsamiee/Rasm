#![feature(default_field_values)]

use std::path::Path;

use criterion::{Criterion, criterion_group, criterion_main};

use crate::workloads::Case;

// --- [COMPOSITION] ----------------------------------------------------------------------

mod server;
mod timing;
mod workloads;

fn benchmarks(criterion: &mut Criterion) {
    timing::run(
        criterion,
        Case::all().filter(|case| match case {
            Case::Mcp { .. } => true,
            Case::Muxer { .. } | Case::Derang { .. } => false,
        }),
        env!("CARGO_BIN_EXE_rasm-bench-ai-echo"),
        Path::new(env!("CARGO_TARGET_TMPDIR")),
    );
}

criterion_group! { name = benches; config = Criterion::default().sample_size(10); targets = benchmarks }
criterion_main!(benches);
