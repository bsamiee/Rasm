#![feature(default_field_values, deref_patterns)]

use core::hint::black_box;

use clap::Parser as _;
use dhat::Alloc;
use rasm_bench::{NativeOptions, NativeReport, assert_digest, measure_heap, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: Alloc = Alloc;

// --- [MODELS] --------------------------------------------------------------------------

struct Runner<'scope> {
    options: &'scope NativeOptions,
    reports: &'scope mut Vec<NativeReport>,
}

impl Runner<'_> {
    fn case<I, O>(&mut self, group: &str, regime: &str, _elements: u64, prepare: impl Fn() -> I, run: impl Fn(I) -> O, verify: impl Fn(&O) -> u64) {
        let name = format!("{group}/{regime}");
        self.reports.extend(self.options.matches(&name).then(|| {
            let expected = verify(&run(prepare()));
            let ((), sample) = measure_heap(|| drop(black_box(run(black_box(prepare())))));
            must(assert_digest(expected, verify(&run(prepare()))));
            must(NativeReport::heap(&name, expected, &[sample]))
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
