#![feature(default_field_values)]

use std::alloc::System;
use std::path::Path;

use clap::Parser as _;
use rasm_bench::{CountingAlloc, NativeOptions, NativeReport, Reallocation, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::InPlace);

// --- [COMPOSITION] ---------------------------------------------------------------------

mod native;
mod server;
mod workloads;

fn main() {
    must(native::run(
        |case, echo, scratch| {
            let (actual, stats) = ALLOCATOR.measure(|| case.run(echo, scratch))?;
            let actual = actual?;
            stats.require_no_retained()?;
            Ok((actual, stats))
        },
        NativeReport::allocation,
        &NativeOptions::parse(),
        env!("CARGO_BIN_EXE_rasm-bench-ai-echo"),
        Path::new(env!("CARGO_TARGET_TMPDIR")),
    ));
}
