#![feature(default_field_values, deref_patterns, error_reporter)]

use std::error::Report;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, request_interactive_qos};

use crate::workloads::{Failure, Scenario};

// --- [COMPOSITION] ----------------------------------------------------------------------

mod workloads;

fn main() -> Result<(), Report<Failure>> {
    request_interactive_qos().map_err(Failure::from)?;
    let options = NativeOptions::parse();
    let reports = Scenario::all()
        .filter(|scenario| options.matches(&scenario.name()))
        .map(|scenario| {
            let workload = scenario.prepare()?;
            let digest = workload.verified()?;
            let samples = core::iter::repeat_with(|| {
                let (result, sample) = RusageCounters::measure(|| workload.execute())?;
                result?;
                Ok::<_, Failure>(sample)
            })
            .take(10)
            .collect::<Result<Vec<_>, _>>()?;
            Ok(NativeReport::counters(&scenario.name(), digest, &samples)?)
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    options.write(&reports).map_err(Failure::from)?;
    Ok(())
}
