#![feature(default_field_values)]

use std::alloc::System;

use cases::matrix;
use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, NeverGrowInPlaceAlloc, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc = NeverGrowInPlaceAlloc::new(System);

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cases;

fn main() {
    let options = NativeOptions::parse();
    let reports = matrix()
        .filter(|case| options.matches(&case.name))
        .map(|case| {
            let (checksum, limits, run) = (case.prepare)();
            let samples = (0..3)
                .map(|_| {
                    let ((), sample) = must(ALLOCATOR.measure(&run));
                    must(sample.require_no_retained());
                    if let Some((allocations, bytes)) = limits {
                        assert!(
                            sample.allocs <= allocations && sample.bytes_allocated <= bytes,
                            "invalidation allocation budget exceeded for {}: {} requests and {} bytes",
                            case.name,
                            sample.allocs,
                            sample.bytes_allocated
                        );
                    }
                    sample
                })
                .collect::<Vec<_>>();
            must(NativeReport::allocation(&case.name, checksum, &samples))
        })
        .collect::<Vec<_>>();
    must(options.write(&reports));
}
