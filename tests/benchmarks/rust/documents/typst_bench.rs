use criterion::{criterion_group, criterion_main};

use crate::timing::Runner;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod timing;
mod typst;

criterion_group! { name = benches; config = timing::criterion(); targets = run }
criterion_main!(benches);

fn run(criterion: &mut criterion::Criterion) { typst::benchmarks(&mut Runner(criterion), true); }
