#![feature(default_field_values)]

use core::iter;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, must, request_interactive_qos};

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() {
    let options = NativeOptions::parse();
    must(request_interactive_qos());
    let reports = workloads::cases(workloads::Measurement::Native)
        .filter(|case| options.matches(&case.name))
        .map(|case| {
            let workloads::Prepared { digest, mut run } = (case.prepare)();
            let samples = iter::repeat_with(|| must(RusageCounters::measure(run.as_mut())).1).take(10).collect::<Vec<_>>();
            must(NativeReport::counters(&case.name, digest, &samples))
        })
        .collect::<Vec<_>>();
    must(options.write(&reports));
}
