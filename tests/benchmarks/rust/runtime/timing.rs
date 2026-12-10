use core::cell::LazyCell;
use core::time::Duration;

use criterion::{BenchmarkId, Criterion};
use rasm_bench::must;

use crate::workloads::{Suite, visit};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(criterion: &mut Criterion, suite: Suite, peer: &'static str) {
    let mut group = criterion.benchmark_group(suite.name());
    must(visit(suite, peer, |_, name, scale, throughput, _, prepare| {
        let prepared = LazyCell::new(|| {
            let prepared = must(prepare());
            must(prepared.verify());
            prepared
        });
        group.throughput(throughput);
        group.bench_function(BenchmarkId::new(name, scale), |bencher| bencher.iter(|| must(prepared.measure())));
        if let Some(prepared) = LazyCell::get(&prepared) {
            must(prepared.verify());
        }
        Ok(())
    }));
    group.finish();
}

#[must_use]
pub(crate) fn configuration() -> Criterion { Criterion::default().sample_size(20).warm_up_time(Duration::from_millis(250)).measurement_time(Duration::from_secs(1)) }
