#![feature(default_field_values)]

use core::hint::black_box;

use tango_bench::{IntoBenchmarks, benchmark_fn, tango_benchmarks};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn paired() -> impl IntoBenchmarks {
    #[cfg(target_os = "macos")]
    rasm_bench::must(rasm_bench::request_interactive_qos());
    workloads::cases(workloads::Measurement::Timing)
        .map(|case| {
            benchmark_fn(case.name, move |bencher| {
                let workloads::Prepared { digest, run } = (case.prepare)();
                black_box(digest);
                bencher.iter(run)
            })
        })
        .collect::<Vec<_>>()
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

tango_benchmarks!(paired());
