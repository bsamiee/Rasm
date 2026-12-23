#![feature(error_reporter, integer_casts, nonpoison_mutex, sync_nonpoison)]

// --- [MODULES] -------------------------------------------------------------------------

mod workloads;

// --- [COMPOSITION] ---------------------------------------------------------------------

rasm_bench::instructions!(workloads::cases());

// --- [ENTRY_POINTS] --------------------------------------------------------------------

gungraun::main!(library_benchmark_groups = cases);
