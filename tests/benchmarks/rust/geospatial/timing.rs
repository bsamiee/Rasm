#![feature(default_field_values)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { rasm_bench::must(rasm_bench::timing(workloads::cases())) }
