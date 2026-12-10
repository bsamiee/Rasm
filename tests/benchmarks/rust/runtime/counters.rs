use clap::Parser as _;
use rasm_bench::{NativeOptions, must};
use rasm_bench_runtime::counters;

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() { must(counters(&NativeOptions::parse(), env!("CARGO_BIN_EXE_runtime-bench-peer"))); }
