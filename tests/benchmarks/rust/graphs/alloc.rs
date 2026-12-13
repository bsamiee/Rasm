#![feature(default_field_values)]

use std::alloc::System;

use cases::matrix;
use clap::Parser as _;
use rasm_bench::{CountingAlloc, NativeOptions, NativeReport, Reallocation, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cases;

fn main() {
    let options = NativeOptions::parse();
    let reports = matrix()
        .filter(|case| options.matches(&case.name))
        .map(|case| {
            let (digest, limit, run) = (case.prepare)();
            let samples = core::iter::repeat_with(|| {
                let ((), sample) = must(ALLOCATOR.measure(&run));
                must(sample.require_no_retained());
                if let Some((requests, bytes)) = limit {
                    assert!(
                        sample.allocs <= requests && sample.bytes_allocated <= bytes,
                        "invalidation allocation budget exceeded for {}: {} requests and {} bytes",
                        case.name,
                        sample.allocs,
                        sample.bytes_allocated
                    );
                }
                sample
            })
            .take(3)
            .collect::<Vec<_>>();
            must(NativeReport::allocation(&case.name, digest, &samples))
        })
        .collect::<Vec<_>>();
    must(options.write(&reports));
}
