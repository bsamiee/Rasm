#![feature(default_field_values)]

use core::hint::black_box;
use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{CountingAlloc, NativeOptions, NativeReport, Reallocation, assert_digest, must};

use crate::workloads::AllocationGate;

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

// --- [MODELS] --------------------------------------------------------------------------

struct Runner {
    options: NativeOptions,
    reports: Vec<NativeReport>,
}

impl Runner {
    fn case<P, W, V, T>(&mut self, name: &str, gate: AllocationGate, prepare: P)
    where
        P: Fn() -> (W, V) + 'static,
        W: Fn() -> T + 'static,
        V: Fn(&T) -> u64 + 'static,
        T: 'static,
    {
        const SAMPLES: usize = 5;
        self.reports.extend(self.options.matches(name).then(|| {
            let (work, verify) = prepare();
            let expected = verify(&work());
            let samples = [(); SAMPLES].map(|()| {
                let ((), stats) = must(ALLOCATOR.measure(|| drop(black_box(work()))));
                assert!(
                    gate == AllocationGate::Balanced || (stats.allocs <= 2 && stats.reallocs == 0),
                    "{name}: only the two batch vectors are allowed; allocated {} blocks and reallocated {} times",
                    stats.allocs,
                    stats.reallocs,
                );
                stats
            });
            must(assert_digest(expected, verify(&work())));
            must(NativeReport::allocation(name, expected, &samples))
        }));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() {
    let mut runner = Runner { options: NativeOptions::parse(), reports: Vec::new() };
    drop(rayon::broadcast(|_| drop(black_box(Box::new(0_u8)))));
    workloads::register(&mut runner);
    must(runner.options.write(&runner.reports));
}
