#![feature(default_field_values, deref_patterns)]

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, must};

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() {
    let options = NativeOptions::parse();
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let reports = workloads::cases()
        .filter(|case| options.matches(&case.name))
        .map(|case| {
            let (digest, run) = (case.prepare)();
            let samples = core::iter::repeat_with(|| must(RusageCounters::measure(&run)).1).take(5).collect::<Vec<_>>();
            must(NativeReport::counters(&case.name, digest, &samples))
        })
        .collect::<Vec<_>>();
    must(options.write(&reports));
}
