#![feature(default_field_values, deref_patterns)]

use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{BenchError, CountingAlloc, NativeOptions, NativeReport, Reallocation, must};

use crate::workloads::{Failure, visit};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum NativeFailure {
    #[error(transparent)]
    Bench(#[from] BenchError),
    #[error(transparent)]
    Workload(Box<Failure>),
}

impl From<Failure> for NativeFailure {
    fn from(value: Failure) -> Self { Self::Workload(Box::new(value)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn run(options: &NativeOptions) -> Result<(), NativeFailure> {
    const NATIVE_SAMPLES: usize = 10;
    let mut reports = Vec::new();
    visit::<NativeFailure>(
        |_| true,
        |domain, name, _, zero_alloc, mut case| {
            let full = format!("{domain}/{name}");
            if !options.matches(&full) {
                return Ok(());
            }
            let digest = case.verify()?;
            let samples = core::iter::repeat_with(|| {
                let (outcome, sample) = ALLOCATOR.measure(|| case.run())?;
                outcome?;
                sample.require_no_retained()?;
                if zero_alloc {
                    sample.require_zero_alloc()?;
                }
                Ok(sample)
            })
            .take(NATIVE_SAMPLES)
            .collect::<Result<Vec<_>, NativeFailure>>()?;
            reports.push(NativeReport::allocation(&full, digest, &samples)?);
            Ok(())
        },
    )?;
    Ok(options.write(&reports)?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { must(run(&NativeOptions::parse())); }
