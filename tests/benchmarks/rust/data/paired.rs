use core::hint::black_box;

use rasm_bench::must;
use rasm_bench_data::{Scenario, Workload};
use tango_bench::{Benchmark, benchmark_fn, tango_benchmarks};

// --- [COMPOSITION] ---------------------------------------------------------------------

fn benchmarks() -> Vec<Benchmark> {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    Scenario::all()
        .filter(|scenario| matches!(scenario.workload, Workload::ParquetLookup))
        .map(|scenario| {
            benchmark_fn(scenario.name(), move |bencher| {
                let prepared = must(scenario.prepare());
                bencher.iter(move || black_box(must(prepared.run())))
            })
        })
        .collect()
}

tango_benchmarks!(benchmarks());
