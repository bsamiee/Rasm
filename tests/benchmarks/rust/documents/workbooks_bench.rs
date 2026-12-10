use criterion::{criterion_group, criterion_main};
use rasm_bench_documents::{Profile, workbooks};

// --- [COMPOSITION] --------------------------------------------------------------------

criterion_group!(benches, run);
criterion_main!(benches);

fn run(criterion: &mut criterion::Criterion) { workbooks::benchmarks(&mut Profile::Timing(criterion)); }
