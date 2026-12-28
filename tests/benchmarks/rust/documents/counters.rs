#![feature(default_field_values, error_reporter, iter_intersperse, nonpoison_mutex, sync_nonpoison)]

// --- [MODULES] -------------------------------------------------------------------------

mod workloads;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { rasm_bench::must(rasm_bench::counters(workloads::cases())) }
