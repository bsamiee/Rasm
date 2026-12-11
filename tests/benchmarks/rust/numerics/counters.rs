#![feature(default_field_values, deref_patterns)]

use clap::Parser as _;
use rasm_bench::{BenchError, NativeOptions, NativeReport, RusageCounters, must};

use crate::workloads::{Failure, visit};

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
    #[cfg(target_os = "macos")]
    rasm_bench::request_interactive_qos().map_err(BenchError::from)?;
    let mut reports = Vec::new();
    visit::<NativeFailure>(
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
            .collect::<Result<Vec<_>, NativeFailure>>()?;
            reports.push(NativeReport::counters(&full, digest, &samples)?);
            Ok(())
        },
    )?;
    Ok(options.write(&reports)?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { must(run(&NativeOptions::parse())); }
