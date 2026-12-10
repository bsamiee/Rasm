use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, must};
use rasm_bench_services::{Failure, measure_native};

// --- [COMPOSITION] ---------------------------------------------------------------------

fn run(options: &NativeOptions) -> Result<(), Failure> {
    #[cfg(target_os = "macos")]
    rasm_bench::request_interactive_qos()?;
    measure_native(
        |fixture| {
            let (actual, sample) = RusageCounters::measure(|| fixture.run())?;
            Ok((actual?, sample))
        },
        NativeReport::counters,
        options,
    )
}

fn main() { must(run(&NativeOptions::parse())); }
