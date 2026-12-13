#![feature(error_reporter)]

use core::hint::black_box;
use std::alloc::System;
use std::error::Report;

use clap::Parser as _;
use rasm_bench::{CountingAlloc, NativeOptions, NativeReport, Reallocation, assert_digest};

use crate::workloads::{BenchResult, DataError, Prepared, Scenario};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn profile(name: &str, prepared: &Prepared) -> BenchResult<NativeReport> {
    let samples = core::iter::repeat_with(|| {
        let (actual, sample) = ALLOCATOR.measure(|| black_box(prepared.run()))?;
        assert_digest(prepared.expected, actual?)?;
        Ok(sample)
    })
    .take(3)
    .collect::<BenchResult<Vec<_>>>()?;
    Ok(NativeReport::allocation(name, prepared.expected, &samples)?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() -> Result<(), Report<DataError>> {
    let options = NativeOptions::parse();
    let reports = Scenario::all()
        .map(|scenario| (format!("arrow/{}/{}", scenario.workload.name(), scenario.parameter()), scenario))
        .filter(|(name, _)| options.matches(name))
        .map(|(name, scenario)| profile(&name, &scenario.prepare()?))
        .collect::<BenchResult<Vec<_>>>()?;
    options.write(&reports).map_err(DataError::from)?;
    Ok(())
}
