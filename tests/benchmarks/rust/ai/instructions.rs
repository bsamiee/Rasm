#![feature(default_field_values, deref_patterns, integer_casts)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

rasm_bench::instructions!(workloads::cases());
gungraun::main!(library_benchmark_groups = cases);
