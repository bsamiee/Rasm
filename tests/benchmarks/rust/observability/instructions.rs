#![feature(error_reporter, integer_casts, nonpoison_mutex, sync_nonpoison)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

rasm_bench::instructions!(workloads::cases());
gungraun::main!(library_benchmark_groups = cases);
