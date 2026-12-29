// --- [COMPOSITION] ---------------------------------------------------------------------

rasm_bench::instructions!(rasm_bench_observability::cases());

// --- [ENTRY_POINTS] --------------------------------------------------------------------

gungraun::main!(library_benchmark_groups = cases);
