#![feature(default_field_values)]

use criterion::{criterion_group, criterion_main};

// --- [COMPOSITION] --------------------------------------------------------------------

mod pdf;
mod regime;
mod timing;
mod workloads;

criterion_group! { name = benches; config = timing::criterion(); targets = run }
criterion_main!(benches);

fn run(criterion: &mut criterion::Criterion) { pdf::benchmarks(&mut timing::Timing(criterion)); }
