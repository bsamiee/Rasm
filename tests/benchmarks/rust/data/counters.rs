use core::hint::black_box;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, assert_digest, request_interactive_qos};

use crate::workloads::{BenchResult, Scenario};

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() -> BenchResult<()> {
    request_interactive_qos()?;
    let options = NativeOptions::parse();
    let reports = Scenario::all()
        .map(|scenario| (format!("arrow/{}/{}", scenario.workload.name(), scenario.parameter()), scenario))
        .filter(|(name, _)| options.matches(name))
        .map(|(name, scenario)| {
            let prepared = scenario.prepare()?;
            let samples = core::iter::repeat_with(|| {
                let (actual, sample) = RusageCounters::measure(|| black_box(prepared.run()))?;
                assert_digest(prepared.expected, actual?)?;
                Ok(sample)
            })
            .take(10)
            .collect::<BenchResult<Vec<_>>>()?;
            Ok(NativeReport::counters(&name, prepared.expected, &samples)?)
        })
        .collect::<BenchResult<Vec<_>>>()?;
    Ok(options.write(&reports)?)
}
