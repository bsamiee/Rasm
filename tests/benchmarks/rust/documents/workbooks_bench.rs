use criterion::{criterion_group, criterion_main};

// --- [COMPOSITION] --------------------------------------------------------------------

mod regime;
mod timing;
mod workbooks;
mod workloads;

criterion_group! { name = benches; config = timing::criterion(); targets = run }
criterion_main!(benches);

fn run(criterion: &mut criterion::Criterion) { workbooks::benchmarks(&mut timing::Timing(criterion)); }
