#![feature(array_try_map, cmp_minmax, default_field_values, integer_casts)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() { rasm_bench::must(rasm_bench::counters(workloads::cases())) }
