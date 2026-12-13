#![feature(iterator_try_collect, nonpoison_mutex, sync_nonpoison)]

use std::alloc::System;

use rasm_bench::{CountingAlloc, Reallocation, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { must(rasm_bench::alloc(&ALLOCATOR, workloads::cases())) }
