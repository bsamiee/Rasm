#![feature(integer_casts, iterator_try_collect)]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

tango_bench::tango_benchmarks!(rasm_bench::paired(workloads::cases()));
