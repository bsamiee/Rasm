#![feature(default_field_values)]

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, must};

use crate::workloads::{Outcome, visit};

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE_SAMPLES: usize = 10;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn run(options: &NativeOptions) -> Outcome<()> {
    #[cfg(target_os = "macos")]
    rasm_bench::request_interactive_qos()?;
    let mut reports = Vec::new();
    visit(
        |_| true,
        |domain, name, _, _, mut case| {
            let full = format!("{domain}/{name}");
            if !options.matches(&full) {
                return Ok(());
            }
            let digest = case.verify()?;
            let samples = core::iter::repeat_with(|| {
                let (outcome, sample) = RusageCounters::measure(|| case.run())?;
                outcome?;
                Ok(sample)
            })
            .take(NATIVE_SAMPLES)
            .collect::<Outcome<Vec<_>>>()?;
            reports.push(NativeReport::counters(&full, digest, &samples)?);
            Ok(())
        },
    )?;
    Ok(options.write(&reports)?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { must(run(&NativeOptions::parse())); }
