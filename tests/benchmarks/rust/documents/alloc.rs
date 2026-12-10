use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NeverGrowInPlaceAlloc, must};
use rasm_bench_documents::{Profile, pdf, typst, workbooks};

// --- [CONSTANTS] ----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc = NeverGrowInPlaceAlloc::new(System);

// --- [COMPOSITION] --------------------------------------------------------------------

fn main() {
    let options = NativeOptions::parse();
    let mut reports = Vec::new();
    let mut profile = Profile::Allocation { allocator: &ALLOCATOR, options: &options, reports: &mut reports };
    pdf::benchmarks(&mut profile);
    typst::benchmarks(&mut profile);
    workbooks::benchmarks(&mut profile);
    must(options.write(&reports));
}
