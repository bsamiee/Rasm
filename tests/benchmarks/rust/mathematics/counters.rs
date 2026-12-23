#![feature(default_field_values, deref_patterns, error_reporter, float_gamma, integer_casts)]

// --- [MODULES] -------------------------------------------------------------------------

mod workloads;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { rasm_bench::must(rasm_bench::counters(workloads::cases())) }
