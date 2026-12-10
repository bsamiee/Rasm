#![feature(default_field_values)]

use core::cell::OnceCell;
use core::error::Error;
use core::fmt;
use core::hint::black_box;

use criterion::{BatchSize, Criterion, Throughput};
use rasm_bench::{NativeOptions, NativeReport, NeverGrowInPlaceAlloc, RusageCounters, assert_digest, must};

// --- [TYPES] --------------------------------------------------------------------------

type Result<T> = core::result::Result<T, Box<dyn Error>>;

#[derive(Debug, Clone, Copy)]
enum Regime {
    Easy,
    Hard,
}

impl Regime {
    const fn name(self) -> &'static str {
        match self {
            Self::Easy => "easy",
            Self::Hard => "hard",
        }
    }
}

// --- [CONSTANTS] ----------------------------------------------------------------------

const NATIVE_SAMPLES: usize = 10;

// --- [MODELS] -------------------------------------------------------------------------

pub enum Profile<'scope> {
    Timing(&'scope mut Criterion),
    Allocation { allocator: &'scope NeverGrowInPlaceAlloc, options: &'scope NativeOptions, reports: &'scope mut Vec<NativeReport> },
    Counters { options: &'scope NativeOptions, reports: &'scope mut Vec<NativeReport> },
}

impl fmt::Debug for Profile<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Timing(_) => "Timing",
            Self::Allocation { .. } => "Allocation",
            Self::Counters { .. } => "Counters",
        })
    }
}

impl Profile<'_> {
    fn selected(&self, name: &str) -> bool {
        match self {
            Self::Timing(_) => true,
            Self::Allocation { options, .. } | Self::Counters { options, .. } => options.matches(name),
        }
    }

    fn case<I, O>(&mut self, group: &str, regime: &str, elements: u64, prepare: impl Fn() -> I, run: impl Fn(I) -> O, verify: impl Fn(&O) -> u64) {
        let name = format!("{group}/{regime}");
        if !self.selected(&name) {
            return;
        }
        match self {
            Self::Timing(criterion) => {
                let mut group = criterion.benchmark_group(group);
                group.throughput(Throughput::Elements(elements)).sample_size(10);
                let verified = OnceCell::new();
                group.bench_function(regime, |bencher| {
                    _ = verified.get_or_init(|| verify(&run(prepare())));
                    bencher.iter_batched(&prepare, |input| black_box(run(black_box(input))), BatchSize::PerIteration);
                });
                group.finish();
            }
            Self::Allocation { allocator, reports, .. } => {
                let expected = verify(&run(prepare()));
                let samples = core::iter::repeat_with(|| {
                    let ((), sample) = must(allocator.measure(|| drop(black_box(run(black_box(prepare()))))));
                    must(sample.require_no_retained());
                    sample
                })
                .take(NATIVE_SAMPLES)
                .collect::<Vec<_>>();
                must(assert_digest(expected, verify(&run(prepare()))));
                reports.push(must(NativeReport::allocation(&name, expected, &samples)));
            }
            Self::Counters { reports, .. } => {
                let expected = verify(&run(prepare()));
                let samples = core::iter::repeat_with(|| {
                    let input = prepare();
                    let (output, sample) = must(RusageCounters::measure(|| black_box(run(black_box(input)))));
                    must(assert_digest(expected, verify(&output)));
                    sample
                })
                .take(NATIVE_SAMPLES)
                .collect::<Vec<_>>();
                reports.push(must(NativeReport::counters(&name, expected, &samples)));
            }
        }
    }
}

// --- [COMPOSITION] --------------------------------------------------------------------

pub mod pdf;
pub mod typst;
pub mod workbooks;
