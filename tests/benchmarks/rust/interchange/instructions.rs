// --- [COMPOSITION] ---------------------------------------------------------------------

rasm_bench::instructions!(rasm_bench_interchange::cases());

// --- [ENTRY_POINTS] --------------------------------------------------------------------

gungraun::main!(library_benchmark_groups = cases);
