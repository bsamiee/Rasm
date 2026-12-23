#![feature(array_try_map, cmp_minmax, default_field_values, integer_casts)]

// --- [MODULES] -------------------------------------------------------------------------

mod workloads;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { rasm_bench::must(rasm_bench::counters(workloads::cases())) }
