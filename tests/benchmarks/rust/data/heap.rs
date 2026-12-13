#![feature(error_reporter)]

use core::hint::black_box;
use std::error::Report;

use clap::Parser as _;
use dhat::Alloc;
use rasm_bench::{NativeOptions, NativeReport, assert_digest, measure_heap};

use crate::workloads::{BenchResult, DataError, Prepared, Scenario};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: Alloc = Alloc;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn profile(name: &str, prepared: &Prepared) -> BenchResult<NativeReport> {
    let (actual, sample) = measure_heap(|| black_box(prepared.run()));
    assert_digest(prepared.expected, actual?)?;
    Ok(NativeReport::heap(name, prepared.expected, &[sample])?)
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
