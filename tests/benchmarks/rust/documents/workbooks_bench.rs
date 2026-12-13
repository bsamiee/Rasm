use criterion::{criterion_group, criterion_main};

use crate::timing::Runner;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod regime;
mod timing;
mod workbooks;

criterion_group! { name = benches; config = timing::criterion(); targets = run }
criterion_main!(benches);

fn run(criterion: &mut criterion::Criterion) { workbooks::benchmarks(&mut Runner(criterion)); }
