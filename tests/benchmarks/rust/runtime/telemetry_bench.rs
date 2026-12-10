#![feature(nonpoison_mutex, sync_nonpoison)]

use criterion::{Criterion, criterion_group, criterion_main};

use crate::workloads::Suite;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod timing;
mod workloads;

fn run(criterion: &mut Criterion) { timing::run(criterion, Suite::Telemetry, env!("CARGO_BIN_EXE_runtime-bench-peer")); }

criterion_group! { name = benches; config = timing::configuration(); targets = run }
criterion_main!(benches);
