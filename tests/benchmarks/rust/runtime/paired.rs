#![feature(error_reporter, nonpoison_mutex, sync_nonpoison)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

tango_bench::tango_benchmarks!(rasm_bench::paired(workloads::cases()));
