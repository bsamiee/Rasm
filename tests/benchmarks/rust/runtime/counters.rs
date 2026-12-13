#![feature(iterator_try_collect, nonpoison_mutex, sync_nonpoison)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { rasm_bench::must(rasm_bench::counters(workloads::cases())) }
