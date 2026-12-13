use core::hint::black_box;
use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{BenchError, CountingAlloc, NativeOptions, NativeReport, Reallocation, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn report(options: &NativeOptions) -> Result<(), BenchError> {
    const NATIVE_SAMPLES: usize = 10;
    let mut reports = Vec::new();
    workloads::visit(|name, _, expected, mut case| {
        let full = format!("{name}/batch");
        if !options.matches(&full) {
            return Ok(());
        }
        case.verify()?;
        let samples = core::iter::repeat_with(|| {
            let (measured, sample) = ALLOCATOR.measure(|| black_box(&mut case).measure())?;
            measured?;
            case.verify_output()?;
            sample.require_zero_alloc()?;
            sample.require_no_retained()?;
            Ok(sample)
        })
        .take(NATIVE_SAMPLES)
        .collect::<Result<Vec<_>, BenchError>>()?;
        reports.push(NativeReport::allocation(&full, expected, &samples)?);
        Ok(())
    })?;
    options.write(&reports)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod corpus;
mod workloads;

fn main() { must(report(&NativeOptions::parse())); }
