#![feature(default_field_values)]

use core::hint::black_box;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, must};

// --- [CONSTANTS] -----------------------------------------------------------------------

const SAMPLES: usize = 5;

// --- [MODELS] --------------------------------------------------------------------------

struct Counters {
    options: NativeOptions,
    reports: Vec<NativeReport>,
}

impl workloads::Runner for Counters {
    fn case<P, W, V, T>(&mut self, name: String, _gate: workloads::AllocationGate, prepare: P)
    where
        P: Fn() -> (W, V) + 'static,
        W: Fn() -> T + 'static,
        V: Fn(&T) -> u64 + 'static,
        T: 'static,
    {
        if !self.options.matches(&name) {
            return;
        }
        let (work, verify) = prepare();
        let expected = verify(&work());
        let samples = [(); SAMPLES].map(|()| {
            let (result, sample) = must(RusageCounters::measure(|| black_box(work())));
            must(rasm_bench::assert_digest(expected, verify(&result)));
            sample
        });
        self.reports.push(must(NativeReport::counters(&name, expected, &samples)));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

fn main() {
    must(rasm_bench::request_interactive_qos());
    let mut runner = Counters { options: NativeOptions::parse(), reports: Vec::new() };
    workloads::register(&mut runner);
    must(runner.options.write(&runner.reports));
}
