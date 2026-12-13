#![feature(default_field_values, float_gamma, integer_casts, iterator_try_collect)]

use std::alloc::System;

use rasm_bench::{CountingAlloc, Reallocation, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { must(rasm_bench::alloc(&ALLOCATOR, workloads::cases())) }
