#![feature(default_field_values, deref_patterns)]

use core::hint::black_box;
#[cfg(not(feature = "heap"))]
use std::alloc::System;

use clap::Parser as _;
#[cfg(feature = "heap")]
use dhat::Alloc;
#[cfg(not(feature = "heap"))]
use rasm_bench::NeverGrowInPlaceAlloc;
#[cfg(feature = "heap")]
use rasm_bench::measure_heap;
use rasm_bench::{NativeOptions, NativeReport, assert_digest, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[cfg(not(feature = "heap"))]
#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc = NeverGrowInPlaceAlloc::new(System);

#[cfg(feature = "heap")]
#[global_allocator]
static ALLOCATOR: Alloc = Alloc;

// --- [MODELS] --------------------------------------------------------------------------

struct Runner<'scope> {
    options: &'scope NativeOptions,
    reports: &'scope mut Vec<NativeReport>,
}

impl Runner<'_> {
    fn case<I, O>(&mut self, group: &str, regime: &str, _elements: u64, prepare: impl Fn() -> I, run: impl Fn(I) -> O, verify: impl Fn(&O) -> u64) {
        #[cfg(not(feature = "heap"))]
        const NATIVE_SAMPLES: usize = 10;
        let name = format!("{group}/{regime}");
        if !self.options.matches(&name) {
            return;
        }
        let expected = verify(&run(prepare()));
        let measure = || drop(black_box(run(black_box(prepare()))));
        #[cfg(not(feature = "heap"))]
        let samples = core::iter::repeat_with(|| must(ALLOCATOR.measure(measure)).1).take(NATIVE_SAMPLES).collect::<Vec<_>>();
        #[cfg(not(feature = "heap"))]
        let report = must(NativeReport::allocation(&name, expected, &samples));
        #[cfg(feature = "heap")]
        let report = {
            let ((), sample) = measure_heap(measure);
            assert_eq!(sample.curr_bytes, 0, "DHAT retained bytes for {name}");
            must(NativeReport::heap(&name, expected, &[sample]))
        };
        must(assert_digest(expected, verify(&run(prepare()))));
        self.reports.push(report);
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
