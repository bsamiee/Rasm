#![feature(default_field_values)]

use core::hint::black_box;

use clap::Parser as _;
use dhat::Alloc;
use rasm_bench::{NativeOptions, NativeReport, NeverGrowInPlaceAlloc, measure_heap, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: NeverGrowInPlaceAlloc<Alloc> = NeverGrowInPlaceAlloc::new(Alloc);

// --- [MODELS] --------------------------------------------------------------------------

struct Runner {
    options: NativeOptions,
    reports: Vec<NativeReport>,
}

impl Runner {
    fn case<P, W, V, T>(&mut self, name: &str, gate: workloads::AllocationGate, prepare: P)
    where
        P: Fn() -> (W, V) + 'static,
        W: Fn() -> T + 'static,
        V: Fn(&T) -> u64 + 'static,
        T: 'static,
    {
        const SAMPLES: usize = 5;
        if !self.options.matches(name) {
            return;
        }
        let (work, verify) = prepare();
        let expected = verify(&work());
        let ((), heap) = measure_heap(|| drop(black_box(work())));
        assert_eq!(heap.curr_bytes, 0, "{name} retained heap blocks");
        let samples = [(); SAMPLES].map(|()| {
            let ((), stats) = must(ALLOCATOR.measure(|| drop(black_box(work()))));
            must(stats.require_no_retained());
            if gate == workloads::AllocationGate::RayBatch {
                assert!(stats.allocs <= 2 && stats.reallocs == 0, "{name}: only the two batch vectors are allowed; allocated {} blocks and reallocated {} times", stats.allocs, stats.reallocs);
            }
            stats
        });
        must(rasm_bench::assert_digest(expected, verify(&work())));
        self.reports.push(must(NativeReport::allocation(name, expected, &samples)));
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
