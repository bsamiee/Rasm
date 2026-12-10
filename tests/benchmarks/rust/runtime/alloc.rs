use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NeverGrowInPlaceAlloc, must};
use rasm_bench_runtime::allocations;

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc = NeverGrowInPlaceAlloc::new(System);

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() { must(allocations(&NativeOptions::parse(), &ALLOCATOR, env!("CARGO_BIN_EXE_runtime-bench-peer"))); }
