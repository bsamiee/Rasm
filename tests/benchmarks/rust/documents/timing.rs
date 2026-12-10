use core::cell::OnceCell;
use core::hint::black_box;
use core::time::Duration;

use criterion::{BatchSize, Criterion, Throughput};
use rasm_bench::must;

use crate::workloads::Runner;

// --- [MODELS] -------------------------------------------------------------------------

pub(crate) struct Timing<'scope>(pub(crate) &'scope mut Criterion);

impl Runner for Timing<'_> {
    fn case<I, O>(&mut self, group: &str, regime: &str, elements: u64, prepare: impl Fn() -> I, run: impl Fn(I) -> O, verify: impl Fn(&O) -> u64) {
        let mut group = self.0.benchmark_group(group);
        group.throughput(Throughput::Elements(elements));
        let verified = OnceCell::new();
        group.bench_function(regime, |bencher| {
            _ = verified.get_or_init(|| verify(&run(prepare())));
            bencher.iter_batched(&prepare, |input| black_box(run(black_box(input))), BatchSize::PerIteration);
        });
        group.finish();
    }
}

// --- [OPERATIONS] ---------------------------------------------------------------------

#[must_use]
pub(crate) fn criterion() -> Criterion {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    Criterion::default().sample_size(10).warm_up_time(Duration::from_millis(500)).measurement_time(Duration::from_secs(1))
}
