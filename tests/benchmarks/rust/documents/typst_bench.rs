use criterion::{criterion_group, criterion_main};

// --- [COMPOSITION] --------------------------------------------------------------------

mod timing;
mod typst;
mod workloads;

criterion_group! { name = benches; config = timing::criterion(); targets = run }
criterion_main!(benches);

fn run(criterion: &mut criterion::Criterion) { typst::benchmarks(&mut timing::Timing(criterion), true); }
