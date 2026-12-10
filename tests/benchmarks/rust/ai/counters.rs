use std::hint::black_box;
use std::path::Path;

use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, assert_digest, must};
use rasm_bench_ai::Case;

// --- [CONSTANTS] ------------------------------------------------------------------------

const ECHO: &str = env!("CARGO_BIN_EXE_rasm-bench-ai-echo");
const SAMPLES: usize = 3;

// --- [COMPOSITION] ----------------------------------------------------------------------

fn main() {
    let options = NativeOptions::parse();
    let scratch = Path::new(env!("CARGO_TARGET_TMPDIR"));
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let reports = Case::all()
        .filter(|case| options.matches(&case.name()))
        .map(|case| {
            let expected = case.expected();
            must(assert_digest(expected, must(case.run(ECHO, scratch))));
            let samples = (0..SAMPLES)
                .map(|_| {
                    let (actual, counters) = must(RusageCounters::measure(|| case.run(ECHO, scratch)));
                    must(assert_digest(expected, black_box(must(actual))));
                    counters
                })
                .collect::<Vec<_>>();
            must(NativeReport::counters(&case.name(), expected, &samples))
        })
        .collect::<Vec<_>>();
    must(options.write(&reports));
}
