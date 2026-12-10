#![feature(nonpoison_mutex, sync_nonpoison)]

use std::alloc::System;
use std::io;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, NeverGrowInPlaceAlloc, must};

use crate::workloads::{AllocationGate, Outcome, Suite, visit};

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE_SAMPLES: usize = 5;

#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc = NeverGrowInPlaceAlloc::new(System);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn run(options: &NativeOptions, peer: &'static str) -> Outcome<()> {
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
                let (result, stats) = ALLOCATOR.measure(|| prepared.measure()).map_err(|error| io::Error::other(format!("{name}: {error}")))?;
                result?;
                match allocation {
                    AllocationGate::Zero => stats.require_zero_alloc()?,
                    AllocationGate::Balanced => (),
                }
                stats.require_no_retained().map_err(|error| io::Error::other(format!("{name}: {error}")))?;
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
