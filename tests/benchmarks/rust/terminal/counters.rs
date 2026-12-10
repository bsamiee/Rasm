use core::hint::black_box;

use clap::Parser as _;
use rasm_bench::{BenchError, NativeOptions, NativeReport, RusageCounters, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE_SAMPLES: usize = 10;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn report(options: &NativeOptions) -> Result<(), BenchError> {
    let mut reports = Vec::new();
    workloads::visit(|name, _, expected, mut case| {
        let full = format!("{name}/batch");
        if !options.matches(&full) {
            return Ok(());
        }
        case.verify()?;
        let samples = core::iter::repeat_with(|| {
            let (measured, sample) = RusageCounters::measure(|| black_box(&mut case).measure())?;
            measured?;
            case.verify_output()?;
            Ok(sample)
        })
        .take(NATIVE_SAMPLES)
        .collect::<Result<Vec<_>, BenchError>>()?;
        reports.push(NativeReport::counters(&full, expected, &samples)?);
        Ok(())
    })?;
    options.write(&reports)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod corpus;
mod workloads;

fn main() {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    must(report(&NativeOptions::parse()));
}
