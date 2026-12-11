use core::hint::black_box;

use rasm_bench::must;
use tango_bench::{Benchmark, benchmark_fn, tango_benchmarks};

use crate::workloads::{Scenario, Workload};

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn benchmarks() -> Vec<Benchmark> {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    Scenario::all()
        .filter(|scenario| match scenario.workload {
            Workload::ParquetLookup => true,
            Workload::ParquetScan | Workload::IpcGroupBy => false,
        })
        .map(|scenario| {
            let name = format!("arrow/{}/{}", scenario.workload.name(), scenario.parameter());
            benchmark_fn(name, move |bencher| {
                let prepared = must(scenario.prepare());
                bencher.iter(move || black_box(must(prepared.run())))
            })
        })
        .collect()
}

tango_benchmarks!(benchmarks());
