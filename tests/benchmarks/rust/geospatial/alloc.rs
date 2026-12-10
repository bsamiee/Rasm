use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, NeverGrowInPlaceAlloc};
use rasm_bench_geospatial::{Failure, Scenario};

// --- [CONSTANTS] ------------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc<System> = NeverGrowInPlaceAlloc::new(System);

// --- [COMPOSITION] ----------------------------------------------------------------------

fn main() -> Result<(), Failure> {
    let options = NativeOptions::parse();
    let reports = Scenario::all()
        .filter(|scenario| options.matches(&scenario.name()))
        .map(|scenario| {
            let workload = scenario.prepare()?;
            let digest = workload.verified()?;
            let samples = core::iter::repeat_with(|| {
                let (result, sample) = ALLOCATOR.measure(|| workload.execute())?;
                result?;
                sample.require_no_retained()?;
                Ok::<_, Failure>(sample)
            })
            .take(3)
            .collect::<Result<Vec<_>, _>>()?;
            Ok(NativeReport::allocation(&scenario.name(), digest, &samples)?)
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    Ok(options.write(&reports)?)
}
