#![feature(default_field_values)]

use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, NeverGrowInPlaceAlloc, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc = NeverGrowInPlaceAlloc::new(System);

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
                must(stats.require_no_retained().map_err(|error| format!("{}: {error}", case.name)));
                stats
            })
            .take(5)
            .collect::<Vec<_>>();
            must(NativeReport::allocation(&case.name, digest, &samples))
        })
        .collect::<Vec<_>>();
    must(options.write(&reports));
}
