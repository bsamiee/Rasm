#![feature(default_field_values, deref_patterns, float_gamma, integer_casts, iterator_try_collect)]
#![expect(clippy::disallowed_methods, reason = "gungraun::main! reads its runner arguments through std::env::args")]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

rasm_bench::instructions!(workloads::cases());
gungraun::main!(library_benchmark_groups = cases);
