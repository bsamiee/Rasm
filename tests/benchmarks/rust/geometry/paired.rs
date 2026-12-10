#![feature(default_field_values)]

use core::hint::black_box;

use tango_bench::{Benchmark, benchmark_fn, tango_benchmarks};

// --- [MODELS] --------------------------------------------------------------------------

struct Paired(Vec<Benchmark>);

impl workloads::Runner for Paired {
    fn case<P, W, V, T>(&mut self, name: String, _gate: workloads::AllocationGate, prepare: P)
    where
        P: Fn() -> (W, V) + 'static,
        W: Fn() -> T + 'static,
        V: Fn(&T) -> u64 + 'static,
        T: 'static,
    {
        self.0.push(benchmark_fn(name, move |bencher| {
            let (work, verify) = prepare();
            let _digest = verify(&work());
            bencher.iter(move || black_box(work()))
        }));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn benchmarks() -> Vec<Benchmark> {
    #[cfg(target_os = "macos")]
    rasm_bench::must(rasm_bench::request_interactive_qos());
    let mut runner = Paired(Vec::new());
    workloads::register(&mut runner);
    runner.0
}

tango_benchmarks!(benchmarks());
