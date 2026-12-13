#![feature(default_field_values, deref_patterns)]

use core::hint::black_box;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, assert_digest, must, request_interactive_qos};

// --- [MODELS] --------------------------------------------------------------------------

struct Runner<'scope> {
    options: &'scope NativeOptions,
    reports: &'scope mut Vec<NativeReport>,
}

impl Runner<'_> {
    fn case<I, O>(&mut self, group: &str, regime: &str, _elements: u64, prepare: impl Fn() -> I, run: impl Fn(I) -> O, verify: impl Fn(&O) -> u64) {
        const NATIVE_SAMPLES: usize = 10;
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

// --- [COMPOSITION] ---------------------------------------------------------------------

mod pdf;
mod regime;
mod typst;
mod workbooks;

fn main() {
    let options = NativeOptions::parse();
    must(request_interactive_qos());
    let mut reports = Vec::new();
    let mut profile = Runner { options: &options, reports: &mut reports };
    pdf::benchmarks(&mut profile);
    typst::benchmarks(&mut profile, true);
    workbooks::benchmarks(&mut profile);
    must(options.write(&reports));
}
