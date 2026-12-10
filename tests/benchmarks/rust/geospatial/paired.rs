use core::hint::black_box;

use rasm_bench::must;
use rasm_bench_geospatial::{Regime, Scenario};
use tango_bench::{IntoBenchmarks, benchmark_fn, tango_benchmarks};

// --- [OPERATIONS] -----------------------------------------------------------------------

fn hot_paths() -> impl IntoBenchmarks {
    [Scenario::Frame(Regime::Easy, 10_000), Scenario::Comfort(Regime::Easy, 720), Scenario::Projection(Regime::Easy, 10_000)].map(|scenario| {
        benchmark_fn(scenario.name(), move |bencher| {
            let workload = must(scenario.prepare());
            black_box(must(workload.verified()));
            bencher.iter(move || must(workload.execute()))
        })
    })
}

// --- [COMPOSITION] ----------------------------------------------------------------------

tango_benchmarks!(hot_paths());
