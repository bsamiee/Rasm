use std::path::Path;

use criterion::{Criterion, criterion_group, criterion_main};
use rasm_bench_ai::{Case, timing};

// --- [COMPOSITION] ----------------------------------------------------------------------

fn benchmarks(criterion: &mut Criterion) { timing(criterion, Case::derang(), env!("CARGO_BIN_EXE_rasm-bench-ai-echo"), Path::new(env!("CARGO_TARGET_TMPDIR"))); }

criterion_group! { name = benches; config = Criterion::default().sample_size(10); targets = benchmarks }
criterion_main!(benches);
