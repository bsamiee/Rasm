#![feature(array_try_map, cmp_minmax, default_field_values, integer_casts, iterator_try_collect)]

use std::alloc::System;

use rasm_bench::{CountingAlloc, Reallocation, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { must(rasm_bench::alloc(&ALLOCATOR, workloads::cases())) }
