#![feature(error_reporter, integer_casts, nonpoison_mutex, sync_nonpoison)]

// --- [MODULES] -------------------------------------------------------------------------

mod workloads;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { rasm_bench::must(rasm_bench::counters(workloads::cases())) }
