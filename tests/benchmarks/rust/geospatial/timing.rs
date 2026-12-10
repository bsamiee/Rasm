use core::cell::LazyCell;
use core::hint::black_box;

use criterion::Criterion;
use rasm_bench::must;

use crate::workloads::Scenario;

// --- [OPERATIONS] -----------------------------------------------------------------------

pub(crate) fn run(scenarios: impl IntoIterator<Item = Scenario>) {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let mut criterion = Criterion::default().sample_size(10).configure_from_args();
    for scenario in scenarios {
        let verified = LazyCell::new(|| {
            let workload = must(scenario.prepare());
            black_box(must(workload.verified()));
            workload
        });
        criterion.bench_function(&scenario.name(), |bencher| {
            let work = LazyCell::force(&verified);
            bencher.iter(|| must(work.execute()));
        });
    }
    criterion.final_summary();
}
