#![feature(array_try_map, cmp_minmax, default_field_values, integer_casts, iterator_try_collect)]
#![expect(clippy::disallowed_methods, reason = "gungraun::main! reads its runner arguments through std::env::args")]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

rasm_bench::instructions!(workloads::cases());
gungraun::main!(library_benchmark_groups = cases);
