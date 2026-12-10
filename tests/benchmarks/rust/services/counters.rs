use clap::Parser as _;
use rasm_bench::{NativeOptions, NativeReport, RusageCounters, must};

// --- [COMPOSITION] ---------------------------------------------------------------------

mod native;
mod workloads;

fn main() {
    must(native::measure_native(
        |fixture| {
            let (actual, sample) = RusageCounters::measure(|| fixture.run())?;
            Ok((actual?, sample))
        },
        NativeReport::counters,
        &NativeOptions::parse(),
    ));
}
