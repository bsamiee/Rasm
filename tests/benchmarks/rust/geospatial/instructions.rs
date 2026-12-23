#![feature(default_field_values)]

// --- [MODULES] -------------------------------------------------------------------------

mod workloads;

// --- [COMPOSITION] ---------------------------------------------------------------------

rasm_bench::instructions!(workloads::cases());

// --- [ENTRY_POINTS] --------------------------------------------------------------------

gungraun::main!(library_benchmark_groups = cases);
