#![feature(error_reporter)]

use core::hint::black_box;
#[cfg(not(feature = "heap"))]
use std::alloc::System;
use std::error::Report;

use clap::Parser as _;
#[cfg(feature = "heap")]
use dhat::Alloc;
#[cfg(not(feature = "heap"))]
use rasm_bench::NeverGrowInPlaceAlloc;
#[cfg(feature = "heap")]
use rasm_bench::measure_heap;
use rasm_bench::{NativeOptions, NativeReport, assert_digest};

use crate::workloads::{BenchResult, DataError, Prepared, Scenario};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[cfg(not(feature = "heap"))]
#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc<System> = NeverGrowInPlaceAlloc::new(System);

#[cfg(feature = "heap")]
#[global_allocator]
static ALLOCATOR: Alloc = Alloc;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[cfg(not(feature = "heap"))]
fn profile(name: &str, prepared: &Prepared) -> BenchResult<NativeReport> {
    let samples = core::iter::repeat_with(|| {
        let (actual, sample) = ALLOCATOR.measure(|| black_box(prepared.run()))?;
        assert_digest(prepared.expected, actual?)?;
        sample.require_no_retained()?;
        Ok(sample)
    })
    .take(3)
    .collect::<BenchResult<Vec<_>>>()?;
    Ok(NativeReport::allocation(name, prepared.expected, &samples)?)
}

#[cfg(feature = "heap")]
fn profile(name: &str, prepared: &Prepared) -> BenchResult<NativeReport> {
    let (actual, sample) = measure_heap(|| black_box(prepared.run()));
    assert_digest(prepared.expected, actual?)?;
    assert_eq!(sample.curr_bytes, 0, "DHAT retained bytes for {name}");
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
