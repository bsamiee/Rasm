#![feature(default_field_values, deref_patterns, error_reporter, float_gamma, integer_casts)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

tango_bench::tango_benchmarks!(rasm_bench::paired(workloads::cases()));
