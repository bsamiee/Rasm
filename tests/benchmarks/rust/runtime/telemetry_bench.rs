use criterion::{Criterion, criterion_group, criterion_main};
use rasm_bench_runtime::{Suite, configuration, timing};

// --- [COMPOSITION] ---------------------------------------------------------------------

fn run(criterion: &mut Criterion) { timing(criterion, Suite::Telemetry, env!("CARGO_BIN_EXE_runtime-bench-peer")); }

criterion_group! { name = benches; config = configuration(); targets = run }
criterion_main!(benches);
