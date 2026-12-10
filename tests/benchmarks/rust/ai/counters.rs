#![feature(default_field_values)]

use std::path::Path;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, must};

// --- [COMPOSITION] ----------------------------------------------------------------------

mod native;
mod server;
mod workloads;

fn main() {
    must(native::run(
        |case, echo, scratch| {
            let (actual, counters) = RusageCounters::measure(|| case.run(echo, scratch))?;
            Ok((actual?, counters))
        },
        NativeReport::counters,
        &NativeOptions::parse(),
        env!("CARGO_BIN_EXE_rasm-bench-ai-echo"),
        Path::new(env!("CARGO_TARGET_TMPDIR")),
    ));
}
