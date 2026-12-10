use core::cell::OnceCell;
use core::hint::black_box;
use core::time::Duration;

use criterion::{BenchmarkId, Criterion, Throughput};
use rasm_bench::must;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let mut criterion = Criterion::default().sample_size(10).warm_up_time(Duration::from_millis(500)).measurement_time(Duration::from_secs(1)).configure_from_args();
    let mut group = criterion.benchmark_group("arrow");
    for scenario in workloads::Scenario::all() {
        let prepared = OnceCell::new();
        let elements = match scenario.workload {
            workloads::Workload::ParquetLookup => u64::from(workloads::LOOKUP_KEYS),
            workloads::Workload::ParquetScan | workloads::Workload::IpcGroupBy => u64::from(scenario.rows),
        };
        group.throughput(Throughput::Elements(elements));
        group.bench_function(BenchmarkId::new(scenario.workload.name(), scenario.parameter()), |bencher| {
            let held = prepared.get_or_init(|| must(scenario.prepare()));
            bencher.iter(|| black_box(must(held.run())));
        });
    }
    group.finish();
    criterion.final_summary();
}
