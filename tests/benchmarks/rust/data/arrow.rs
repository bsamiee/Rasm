use core::cell::OnceCell;
use core::hint::black_box;
use core::time::Duration;

use criterion::{BenchmarkId, Criterion, Throughput};
use rasm_bench::must;
use rasm_bench_data::Scenario;

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let mut criterion = Criterion::default().sample_size(10).warm_up_time(Duration::from_millis(500)).measurement_time(Duration::from_secs(1)).configure_from_args();
    let mut group = criterion.benchmark_group("arrow");
    for scenario in Scenario::all() {
        let prepared = OnceCell::new();
        group.throughput(Throughput::Elements(scenario.elements()));
        group.bench_function(BenchmarkId::new(scenario.workload.name(), scenario.parameter()), |bencher| {
            let held = prepared.get_or_init(|| must(scenario.prepare()));
            bencher.iter(|| black_box(must(held.run())));
        });
    }
    group.finish();
    criterion.final_summary();
}
