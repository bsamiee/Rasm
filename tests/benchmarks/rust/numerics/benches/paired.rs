use rasm_bench_numerics::HotPath;
use tango_bench::{Benchmark, benchmark_fn, tango_benchmarks};

// --- [COMPOSITION] ---------------------------------------------------------------------

fn benchmarks() -> Vec<Benchmark> { HotPath::ALL.into_iter().map(|path| benchmark_fn(path.name(), move |bencher| bencher.iter(path.prepare()))).collect() }

tango_benchmarks!(benchmarks());
