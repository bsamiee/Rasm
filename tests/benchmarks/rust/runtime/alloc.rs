#![feature(nonpoison_mutex, sync_nonpoison)]

use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{CountingAlloc, NativeOptions, NativeReport, Reallocation, must};

use crate::workloads::{AllocationGate, Outcome, Suite, visit};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn run(options: &NativeOptions, peer: &'static str) -> Outcome<()> {
    const NATIVE_SAMPLES: usize = 5;
    visit(Suite::Process, peer, |full, _, _, _, _, prepare| {
        if options.matches(&full) {
            _ = prepare()?.verify()?;
        }
        Ok(())
    })?;
    let mut reports = Vec::new();
    for suite in [Suite::Telemetry, Suite::Process, Suite::Cli] {
        visit(suite, peer, |name, _, _, _, allocation, prepare| {
            if !options.matches(&name) {
                return Ok(());
            }
            let prepared = prepare()?;
            let expected = prepared.verify()?;
            let samples = core::iter::repeat_with(|| {
                let (result, stats) = ALLOCATOR.measure(|| prepared.measure())?;
                result?;
                match allocation {
                    AllocationGate::Zero => stats.require_zero_alloc()?,
                    AllocationGate::Balanced => (),
                }
                stats.require_no_retained()?;
                Ok(stats)
            })
            .take(NATIVE_SAMPLES)
            .collect::<Outcome<Vec<_>>>()?;
            prepared.verify()?;
            reports.push(NativeReport::allocation(&name, expected, &samples)?);
            Ok(())
        })?;
    }
    Ok(options.write(&reports)?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { must(run(&NativeOptions::parse(), env!("CARGO_BIN_EXE_runtime-bench-peer"))); }
