#![feature(default_field_values, deref_patterns)]

use core::hint::black_box;
use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{CountingAlloc, NativeOptions, NativeReport, Reallocation, assert_digest, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [MODELS] --------------------------------------------------------------------------

struct Runner<'scope> {
    options: &'scope NativeOptions,
    reports: &'scope mut Vec<NativeReport>,
}

impl Runner<'_> {
    fn case<I, O>(&mut self, group: &str, regime: &str, _elements: u64, prepare: impl Fn() -> I, run: impl Fn(I) -> O, verify: impl Fn(&O) -> u64) {
        const SAMPLES: usize = 10;
        let name = format!("{group}/{regime}");
        self.reports.extend(self.options.matches(&name).then(|| {
            let expected = verify(&run(prepare()));
            let samples = core::iter::repeat_with(|| must(ALLOCATOR.measure(|| drop(black_box(run(black_box(prepare())))))).1).take(SAMPLES).collect::<Vec<_>>();
            must(assert_digest(expected, verify(&run(prepare()))));
            must(NativeReport::allocation(&name, expected, &samples))
        }));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod pdf;
mod regime;
mod typst;
mod workbooks;

fn main() {
    let options = NativeOptions::parse();
    let mut reports = Vec::new();
    let mut profile = Runner { options: &options, reports: &mut reports };
    pdf::benchmarks(&mut profile);
    typst::benchmarks(&mut profile, false);
    workbooks::benchmarks(&mut profile);
    must(options.write(&reports));
}
