#![feature(default_field_values, error_reporter, iter_intersperse)]

// --- [MODULES] -------------------------------------------------------------------------

mod workloads;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { rasm_bench::must(rasm_bench::counters(workloads::cases())) }
