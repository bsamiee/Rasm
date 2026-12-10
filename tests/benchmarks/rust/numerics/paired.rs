#![feature(default_field_values)]

use core::hint::black_box;

use rasm_bench::must;
use tango_bench::{Benchmark, benchmark_fn, tango_benchmarks};

use crate::workloads::{Domain, visit};

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOT_PATHS: [(Domain, &str); 3] = [(Domain::SignalProcessing, "fft/radix-2/1024"), (Domain::SignalProcessing, "fft/mixed/15000"), (Domain::DynamicSimulation, "lumped-rhs/stiff/168-hours")];

// --- [OPERATIONS] ----------------------------------------------------------------------

fn prepare(domain: Domain, target: &str) -> impl FnMut() {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let mut found = None;
    must(visit(
        |candidate| candidate == domain,
        |_, name, _, _, case| {
            if name == target {
                found = Some(case);
            }
            Ok(())
        },
    ));
    let mut case = must(found.ok_or("missing hot path benchmark case"));
    _ = black_box(must(case.verify()));
    move || must(case.run())
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn benchmarks() -> Vec<Benchmark> { HOT_PATHS.into_iter().map(|(domain, target)| benchmark_fn(format!("{}/{target}", domain.name()), move |bencher| bencher.iter(prepare(domain, target)))).collect() }

tango_benchmarks!(benchmarks());
