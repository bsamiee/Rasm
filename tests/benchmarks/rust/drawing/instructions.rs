#![feature(array_try_map, cmp_minmax, default_field_values, integer_casts, iterator_try_collect)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

rasm_bench::instructions!(workloads::cases());
gungraun::main!(library_benchmark_groups = cases);
