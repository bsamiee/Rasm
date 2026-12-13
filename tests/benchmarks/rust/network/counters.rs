#![feature(integer_casts, iterator_try_collect)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { rasm_bench::must(rasm_bench::counters(workloads::cases())) }
