#![feature(default_field_values)]

use cases::matrix;
use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, must, request_interactive_qos};

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cases;

fn main() {
    let options = NativeOptions::parse();
    must(request_interactive_qos());
    let reports = matrix()
        .filter(|case| options.matches(&case.name))
        .map(|case| {
            let (checksum, _, run) = (case.prepare)();
            let samples = (0..7).map(|_| must(RusageCounters::measure(&run)).1).collect::<Vec<_>>();
            must(NativeReport::counters(&case.name, checksum, &samples))
        })
        .collect::<Vec<_>>();
    must(options.write(&reports));
}
