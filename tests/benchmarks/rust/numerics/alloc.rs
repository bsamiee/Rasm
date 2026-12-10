#![feature(default_field_values)]

use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, NeverGrowInPlaceAlloc, must};

use crate::workloads::{Outcome, visit};

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE_SAMPLES: usize = 10;

#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc = NeverGrowInPlaceAlloc::new(System);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn run(options: &NativeOptions) -> Outcome<()> {
    let mut reports = Vec::new();
    visit(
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
            .collect::<Outcome<Vec<_>>>()?;
            reports.push(NativeReport::allocation(&full, digest, &samples)?);
            Ok(())
        },
    )?;
    Ok(options.write(&reports)?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { must(run(&NativeOptions::parse())); }
