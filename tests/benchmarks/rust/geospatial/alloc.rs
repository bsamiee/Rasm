#![feature(default_field_values, deref_patterns, error_reporter)]

use std::alloc::System;
use std::error::Report;

use clap::Parser as _;
use rasm_bench::{CountingAlloc, NativeOptions, NativeReport, Reallocation};

use crate::workloads::{Failure, Scenario};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() -> Result<(), Report<Failure>> {
    #[cfg(target_os = "macos")]
    rasm_bench::request_interactive_qos().map_err(Failure::from)?;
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
    options.write(&reports).map_err(Failure::from)?;
    Ok(())
}
