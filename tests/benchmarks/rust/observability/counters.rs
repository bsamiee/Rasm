#![feature(error_reporter, nonpoison_mutex, sync_nonpoison)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { rasm_bench::must(rasm_bench::counters(workloads::cases())) }
