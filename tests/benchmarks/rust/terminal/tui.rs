use core::hint::black_box;

use criterion::{Criterion, Throughput};
use rasm_bench::must;
use rasm_bench_terminal::cases;

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() {
    let mut criterion = Criterion::default().configure_from_args();
    for mut case in must(cases()) {
        must(case.verify());
        let mut group = criterion.benchmark_group(case.name);
        group.throughput(Throughput::Elements(case.elements));
        group.bench_function("batch", |bencher| bencher.iter(|| black_box(must(black_box(&mut case).measure()))));
        group.finish();
    }
    #[cfg(unix)]
    dispatch::bench(&mut criterion);
    criterion.final_summary();
}

#[cfg(unix)]
mod dispatch;
