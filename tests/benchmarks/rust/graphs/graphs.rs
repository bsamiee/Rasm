#![feature(default_field_values)]

use core::cell::OnceCell;
use core::hint::black_box;

use cases::matrix;
use criterion::{Criterion, criterion_group, criterion_main};

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cases;

fn graphs(criterion: &mut Criterion) {
    #[cfg(target_os = "macos")]
    rasm_bench::must(rasm_bench::request_interactive_qos());
    for case in matrix() {
        let prepared = OnceCell::new();
        criterion.bench_function(&case.name, |bencher| {
            let (digest, _, run) = prepared.get_or_init(|| (case.prepare)());
            black_box(digest);
            bencher.iter(run);
        });
    }
}

criterion_group!(benchmarks, graphs);
criterion_main!(benchmarks);
