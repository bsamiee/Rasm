#![feature(default_field_values, deref_patterns)]

use criterion::{criterion_group, criterion_main};

use crate::timing::Runner;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod pdf;
mod regime;
mod timing;

criterion_group! { name = benches; config = timing::criterion(); targets = run }
criterion_main!(benches);

fn run(criterion: &mut criterion::Criterion) { pdf::benchmarks(&mut Runner(criterion)); }
