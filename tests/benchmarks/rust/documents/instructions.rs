#![feature(default_field_values, error_reporter)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

rasm_bench::instructions!(workloads::cases());
gungraun::main!(library_benchmark_groups = cases);
