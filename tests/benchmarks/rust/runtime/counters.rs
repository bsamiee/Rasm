#![feature(nonpoison_mutex, sync_nonpoison)]

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, must};

use crate::workloads::{Outcome, Suite, visit};

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE_SAMPLES: usize = 5;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn run(options: &NativeOptions, peer: &'static str) -> Outcome<()> {
    #[cfg(target_os = "macos")]
    rasm_bench::request_interactive_qos()?;
    let mut reports = Vec::new();
    for suite in [Suite::Telemetry, Suite::Process, Suite::Cli] {
        visit(suite, peer, |name, _, _, _, _, prepare| {
            if !options.matches(&name) {
                return Ok(());
            }
            let prepared = prepare()?;
            let expected = prepared.verify()?;
            let samples = core::iter::repeat_with(|| {
                let (result, stats) = RusageCounters::measure(|| prepared.measure())?;
                result?;
                Ok(stats)
            })
            .take(NATIVE_SAMPLES)
            .collect::<Outcome<Vec<_>>>()?;
            prepared.verify()?;
            reports.push(NativeReport::counters(&name, expected, &samples)?);
            Ok(())
        })?;
    }
    Ok(options.write(&reports)?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { must(run(&NativeOptions::parse(), env!("CARGO_BIN_EXE_runtime-bench-peer"))); }
