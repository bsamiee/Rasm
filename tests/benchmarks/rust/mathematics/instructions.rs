#![feature(default_field_values, deref_patterns, error_reporter, float_gamma, integer_casts)]

// --- [MODULES] -------------------------------------------------------------------------

mod workloads;

// --- [COMPOSITION] ---------------------------------------------------------------------

rasm_bench::instructions!(workloads::cases());

// --- [ENTRY_POINTS] --------------------------------------------------------------------

gungraun::main!(library_benchmark_groups = cases);
