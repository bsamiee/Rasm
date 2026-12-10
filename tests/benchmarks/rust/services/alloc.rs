use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, NeverGrowInPlaceAlloc, must};
use rasm_bench_services::measure_native;

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc = NeverGrowInPlaceAlloc::new(System);

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() {
    must(measure_native(
        |fixture| {
            let (actual, sample) = ALLOCATOR.measure(|| fixture.run())?;
            sample.require_no_retained()?;
            Ok((actual?, sample))
        },
        NativeReport::allocation,
        &NativeOptions::parse(),
    ));
}
