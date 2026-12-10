use core::hint::black_box;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, assert_digest, request_interactive_qos};
use rasm_bench_data::{BenchResult, Scenario};

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() -> BenchResult<()> {
    request_interactive_qos()?;
    let options = NativeOptions::parse();
    let reports = Scenario::all()
        .filter(|scenario| options.matches(&scenario.name()))
        .map(|scenario| {
            let prepared = scenario.prepare()?;
            let samples = core::iter::repeat_with(|| {
                let (actual, sample) = RusageCounters::measure(|| black_box(prepared.run()))?;
                assert_digest(prepared.expected(), actual?)?;
                Ok(sample)
            })
            .take(10)
            .collect::<BenchResult<Vec<_>>>()?;
            Ok(NativeReport::counters(&scenario.name(), prepared.expected(), &samples)?)
        })
        .collect::<BenchResult<Vec<_>>>()?;
    Ok(options.write(&reports)?)
}
