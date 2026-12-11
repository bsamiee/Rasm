#![feature(default_field_values, deref_patterns)]

use core::hint::black_box;

use rasm_bench::must;
use tango_bench::{IntoBenchmarks, benchmark_fn, tango_benchmarks};

use crate::workloads::Scenario;

// --- [OPERATIONS] -----------------------------------------------------------------------

fn hot_paths() -> impl IntoBenchmarks {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    Scenario::all()
        .filter(|scenario| match scenario {
            Scenario::Frame(_, 10_000) | Scenario::Comfort(_, 720) | Scenario::Projection(_, 10_000) => true,
            Scenario::Dome(_) | Scenario::Exposure(..) | Scenario::Epw(_) | Scenario::Comfort(..) | Scenario::Grid { .. } | Scenario::Projection(..) | Scenario::Frame(..) => false,
        })
        .map(|scenario| {
            benchmark_fn(scenario.name(), move |bencher| {
                let workload = must(scenario.prepare());
                black_box(must(workload.verified()));
                bencher.iter(move || must(workload.execute()))
            })
        })
        .collect::<Vec<_>>()
}

// --- [COMPOSITION] ----------------------------------------------------------------------

mod workloads;

tango_benchmarks!(hot_paths());
