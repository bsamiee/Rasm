use core::hint::black_box;

use criterion::{Criterion, Throughput};
use rasm_bench::must;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod corpus;
#[cfg(unix)]
mod dispatch;
mod workloads;

fn main() {
    let mut criterion = Criterion::default().configure_from_args();
    must(workloads::visit(|name, elements, _, mut case| {
        let mut ran = false;
        let mut group = criterion.benchmark_group(name);
        group.throughput(Throughput::Elements(elements));
        group.bench_function("batch", |bencher| {
            if !ran {
                must(case.verify());
                ran = true;
            }
            bencher.iter(|| must(black_box(&mut case).measure()));
        });
        if ran {
            must(case.verify_output());
        }
        group.finish();
        Ok(())
    }));
    #[cfg(unix)]
    dispatch::bench(&mut criterion);
    criterion.final_summary();
}
