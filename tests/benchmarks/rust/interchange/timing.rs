#![feature(default_field_values, deref_patterns)]

use core::cell::OnceCell;

use criterion::{Criterion, criterion_group, criterion_main};

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn timing(criterion: &mut Criterion) {
    #[cfg(target_os = "macos")]
    rasm_bench::must(rasm_bench::request_interactive_qos());
    for case in workloads::cases() {
        let prepared = OnceCell::new();
        criterion.bench_function(&case.name, |bencher| {
            let (_, run) = prepared.get_or_init(|| (case.prepare)());
            bencher.iter(run);
        });
    }
}

criterion_group!(benches, timing);
criterion_main!(benches);
