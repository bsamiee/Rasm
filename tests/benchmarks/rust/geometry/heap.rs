#![feature(default_field_values)]

use core::hint::black_box;

use clap::Parser as _;
use dhat::Alloc;
use rasm_bench::{NativeOptions, NativeReport, assert_digest, measure_heap, must};

use crate::workloads::AllocationGate;

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: Alloc = Alloc;

// --- [MODELS] --------------------------------------------------------------------------

struct Runner {
    options: NativeOptions,
    reports: Vec<NativeReport>,
}

impl Runner {
    fn case<P, W, V, T>(&mut self, name: &str, _gate: AllocationGate, prepare: P)
    where
        P: Fn() -> (W, V) + 'static,
        W: Fn() -> T + 'static,
        V: Fn(&T) -> u64 + 'static,
        T: 'static,
    {
        self.reports.extend(self.options.matches(name).then(|| {
            let (work, verify) = prepare();
            let expected = verify(&work());
            let ((), sample) = measure_heap(|| drop(black_box(work())));
            must(assert_digest(expected, verify(&work())));
            must(NativeReport::heap(name, expected, &[sample]))
        }));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() {
    let mut runner = Runner { options: NativeOptions::parse(), reports: Vec::new() };
    _ = measure_heap(|| drop(rayon::broadcast(|_| drop(black_box(Box::new(0_u8))))));
    workloads::register(&mut runner);
    must(runner.options.write(&runner.reports));
}
