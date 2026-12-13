#![feature(default_field_values, deref_patterns)]

use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{BenchError, CountingAlloc, NativeOptions, NativeReport, Reallocation, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[error("retained allocation in {case}")]
struct Retained {
    case: String,
    #[source]
    source: BenchError,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() {
    let options = NativeOptions::parse();
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let reports = workloads::cases()
        .filter(|case| options.matches(&case.name))
        .map(|case| {
            let (digest, run) = (case.prepare)();
            let samples = core::iter::repeat_with(|| {
                let ((), stats) = must(ALLOCATOR.measure(&run));
                must(stats.require_no_retained().map_err(|source| Retained { case: case.name.clone(), source }));
                stats
            })
            .take(5)
            .collect::<Vec<_>>();
            must(NativeReport::allocation(&case.name, digest, &samples))
        })
        .collect::<Vec<_>>();
    must(options.write(&reports));
}
