use criterion::{criterion_group, criterion_main};
use rasm_bench_documents::{Profile, typst};

// --- [COMPOSITION] --------------------------------------------------------------------

criterion_group!(benches, run);
criterion_main!(benches);

fn run(criterion: &mut criterion::Criterion) { typst::benchmarks(&mut Profile::Timing(criterion)); }
