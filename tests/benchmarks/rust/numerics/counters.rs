#![feature(default_field_values, deref_patterns, error_reporter, float_gamma, integer_casts)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { rasm_bench::must(rasm_bench::counters(workloads::cases())) }
