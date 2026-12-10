use core::hint::black_box;

use clap::Parser as _;
use rasm_bench::{BenchError, NativeOptions, NativeReport, RusageCounters, assert_digest, must, request_interactive_qos};
use rasm_bench_terminal::{NATIVE_SAMPLES, cases};

// --- [COMPOSITION] ---------------------------------------------------------------------

fn report(options: NativeOptions) -> Result<(), BenchError> {
    let reports = cases()?
        .into_iter()
        .filter(|case| options.matches(&format!("{}/batch", case.name)))
        .map(|mut case| {
            case.verify()?;
            let samples = (0..NATIVE_SAMPLES)
                .map(|_| {
                    let (measured, sample) = RusageCounters::measure(|| black_box(black_box(&mut case).measure()))?;
                    assert_digest(case.expected, measured?)?;
                    Ok(sample)
                })
                .collect::<Result<Vec<_>, BenchError>>()?;
            NativeReport::counters(&format!("{}/batch", case.name), case.expected, &samples)
        })
        .collect::<Result<Vec<_>, _>>()?;
    options.write(&reports)
}

fn main() {
    must(request_interactive_qos());
    must(report(NativeOptions::parse()));
}
