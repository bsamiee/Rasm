#![feature(default_field_values, integer_casts)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

tango_bench::tango_benchmarks!(rasm_bench::paired(workloads::cases()));
