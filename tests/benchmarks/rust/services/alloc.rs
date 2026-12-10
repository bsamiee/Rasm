use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, NeverGrowInPlaceAlloc, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc = NeverGrowInPlaceAlloc::new(System);

// --- [COMPOSITION] ---------------------------------------------------------------------

mod native;
mod workloads;

fn main() {
    must(native::measure_native(
        |fixture| {
            let (actual, sample) = ALLOCATOR.measure(|| fixture.run())?;
            let actual = actual?;
            sample.require_no_retained()?;
            Ok((actual, sample))
        },
        NativeReport::allocation,
        &NativeOptions::parse(),
    ));
}
