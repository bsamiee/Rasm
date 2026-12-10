#![feature(default_field_values)]

use core::hint::black_box;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, assert_digest, must, request_interactive_qos};

use crate::workloads::Runner;

// --- [CONSTANTS] ----------------------------------------------------------------------

const NATIVE_SAMPLES: usize = 10;

// --- [MODELS] -------------------------------------------------------------------------

struct Counters<'scope> {
    options: &'scope NativeOptions,
    reports: &'scope mut Vec<NativeReport>,
}

impl Runner for Counters<'_> {
    fn case<I, O>(&mut self, group: &str, regime: &str, _elements: u64, prepare: impl Fn() -> I, run: impl Fn(I) -> O, verify: impl Fn(&O) -> u64) {
        let name = format!("{group}/{regime}");
        if !self.options.matches(&name) {
            return;
        }
        let expected = verify(&run(prepare()));
        let samples = core::iter::repeat_with(|| {
            let input = prepare();
            let (output, sample) = must(RusageCounters::measure(|| black_box(run(black_box(input)))));
            must(assert_digest(expected, verify(&output)));
            sample
        })
        .take(NATIVE_SAMPLES)
        .collect::<Vec<_>>();
        self.reports.push(must(NativeReport::counters(&name, expected, &samples)));
    }
}

// --- [COMPOSITION] --------------------------------------------------------------------

mod pdf;
mod regime;
mod typst;
mod workbooks;
mod workloads;

fn main() {
    let options = NativeOptions::parse();
    must(request_interactive_qos());
    let mut reports = Vec::new();
    let mut profile = Counters { options: &options, reports: &mut reports };
    pdf::benchmarks(&mut profile);
    typst::benchmarks(&mut profile, true);
    workbooks::benchmarks(&mut profile);
    must(options.write(&reports));
}
