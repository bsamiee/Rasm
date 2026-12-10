#![feature(default_field_values)]

use core::hint::black_box;

use cases::matrix;
use tango_bench::{Benchmark, benchmark_fn, tango_benchmarks};

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cases;

fn paired() -> Vec<Benchmark> {
    #[cfg(target_os = "macos")]
    rasm_bench::must(rasm_bench::request_interactive_qos());
    matrix()
        .map(|case| {
            benchmark_fn(case.name, move |bencher| {
                let (digest, _, run) = (case.prepare)();
                black_box(digest);
                bencher.iter(run)
            })
        })
        .collect()
}

tango_benchmarks!(paired());
