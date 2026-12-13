#![feature(iterator_try_collect, nonpoison_mutex, sync_nonpoison)]
#![expect(clippy::disallowed_methods, reason = "gungraun::main! reads its runner arguments through std::env::args")]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

rasm_bench::instructions!(workloads::cases());
gungraun::main!(library_benchmark_groups = cases);
