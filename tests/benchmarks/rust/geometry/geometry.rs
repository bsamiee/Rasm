#![feature(default_field_values)]

use core::cell::OnceCell;
use core::hint::black_box;

use criterion::{BatchSize, Criterion};
use rasm_bench::must;

// --- [MODELS] --------------------------------------------------------------------------

struct Timing(Criterion);

impl workloads::Runner for Timing {
    fn case<P, W, V, T>(&mut self, name: String, _gate: workloads::AllocationGate, prepare: P)
    where
        P: Fn() -> (W, V) + 'static,
        W: Fn() -> T + 'static,
        V: Fn(&T) -> u64 + 'static,
        T: 'static,
    {
        let prepared = OnceCell::new();
        self.0.bench_function(&name, |bencher| {
            let (work, _, _) = prepared.get_or_init(|| {
                let (work, verify) = prepare();
                let expected = verify(&work());
                (work, verify, expected)
            });
            bencher.iter_batched(|| (), |()| black_box(work()), BatchSize::PerIteration);
        });
        if let Some((work, verify, expected)) = prepared.into_inner() {
            must(rasm_bench::assert_digest(expected, verify(&work())));
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let mut runner = Timing(Criterion::default().configure_from_args());
    workloads::register(&mut runner);
    runner.0.final_summary();
}
