use criterion::{criterion_group, criterion_main};
use rasm_bench_documents::{Profile, pdf};

// --- [COMPOSITION] --------------------------------------------------------------------

criterion_group!(benches, run);
criterion_main!(benches);

fn run(criterion: &mut criterion::Criterion) { pdf::benchmarks(&mut Profile::Timing(criterion)); }
