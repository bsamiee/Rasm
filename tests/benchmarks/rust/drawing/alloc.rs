#![feature(default_field_values)]

use core::iter;
use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{CountingAlloc, NativeOptions, NativeReport, Reallocation, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() {
    let options = NativeOptions::parse();
    let reports = workloads::cases(workloads::Measurement::Native)
        .filter(|case| options.matches(&case.name))
        .map(|case| {
            let workloads::Prepared { digest, mut run } = (case.prepare)();
            let samples = iter::repeat_with(|| {
                let ((), stats) = must(ALLOCATOR.measure(run.as_mut()));
                must(stats.require_no_retained());
                stats
            })
            .take(10)
            .collect::<Vec<_>>();
            must(NativeReport::allocation(&case.name, digest, &samples))
        })
        .collect::<Vec<_>>();
    must(options.write(&reports));
}
