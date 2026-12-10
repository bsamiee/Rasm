#![feature(default_field_values)]

use core::hint::black_box;

use criterion::{Criterion, criterion_group, criterion_main};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn drawing(criterion: &mut Criterion) {
    #[cfg(target_os = "macos")]
    rasm_bench::must(rasm_bench::request_interactive_qos());
    for case in workloads::cases(workloads::Measurement::Timing) {
        let mut prepared = None;
        criterion.bench_function(&case.name, |bencher| {
            let workloads::Prepared { digest, run } = prepared.get_or_insert_with(|| (case.prepare)());
            black_box(digest);
            bencher.iter(run.as_mut());
        });
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

criterion_group!(benches, drawing);
criterion_main!(benches);
