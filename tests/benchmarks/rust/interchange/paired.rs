#![feature(default_field_values, deref_patterns)]

use core::cell::OnceCell;
use std::rc::Rc;

use tango_bench::{Benchmark, benchmark_fn, tango_benchmarks};

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn benchmarks() -> Vec<Benchmark> {
    #[cfg(target_os = "macos")]
    rasm_bench::must(rasm_bench::request_interactive_qos());
    workloads::cases()
        .map(|case| {
            let held = OnceCell::<Rc<dyn Fn()>>::new();
            benchmark_fn(case.name, move |bencher| {
                let run = Rc::clone(held.get_or_init(|| Rc::from((case.prepare)().1)));
                bencher.iter(move || run())
            })
        })
        .collect()
}

tango_benchmarks!(benchmarks());
