#![feature(nonpoison_mutex, sync_nonpoison)]

use core::cell::LazyCell;
use core::hash::{Hash, Hasher};
use core::hint::black_box;
use core::time::Duration;
use std::error::Error;
use std::io;

use criterion::{BenchmarkId, Criterion, Throughput};
use rasm_bench::{NativeOptions, NativeReport, NeverGrowInPlaceAlloc, RusageCounters, Xxh3, assert_digest, must};

// --- [TYPES] ---------------------------------------------------------------------------

type Outcome<T> = Result<T, Box<dyn Error>>;
type Execution = dyn Fn(Validation) -> Outcome<u64>;

#[derive(Debug, Clone, Copy)]
pub enum Suite {
    Telemetry,
    Process,
    Cli,
}

impl Suite {
    const fn name(self) -> &'static str {
        match self {
            Self::Telemetry => "telemetry",
            Self::Process => "process",
            Self::Cli => "cli",
        }
    }

    fn cases(self, peer: &'static str) -> Vec<Case> {
        match self {
            Self::Telemetry => telemetry::cases(),
            Self::Process => process::cases(peer),
            Self::Cli => cli::cases(),
        }
    }
}

#[derive(Debug, Clone, Copy)]
enum Validation {
    Measure,
    Verify,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Regime {
    Easy,
    Hard,
}

#[derive(Clone, Copy, Debug)]
enum AllocationGate {
    Balanced,
    Zero,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUITES: [Suite; 3] = [Suite::Telemetry, Suite::Process, Suite::Cli];
const NATIVE_SAMPLES: usize = 5;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Debug)]
struct Id {
    suite: Suite,
    name: &'static str,
    scale: &'static str,
    throughput: Throughput,
    allocation: AllocationGate,
}

impl Id {
    fn full(&self) -> String { format!("{}/{}/{}", self.suite.name(), self.name, self.scale) }
}

struct Case {
    id: Id,
    prepare: Box<dyn FnOnce() -> Outcome<Prepared>>,
}

impl Case {
    fn new<F: 'static, O: 'static>(id: Id, setup: impl FnOnce() -> Outcome<(F, u64)> + 'static, run: impl Fn(&F) -> Outcome<O> + 'static, oracle: impl Fn(&O) -> Outcome<u64> + 'static) -> Self {
        Self {
            id,
            prepare: Box::new(move || {
                let (fixture, expected) = setup()?;
                Ok(Prepared {
                    expected,
                    execute: Box::new(move |validation| {
                        let output = black_box(run(black_box(&fixture))?);
                        match validation {
                            Validation::Measure => Ok(0),
                            Validation::Verify => oracle(&output),
                        }
                    }),
                })
            }),
        }
    }
}

struct Prepared {
    expected: u64,
    execute: Box<Execution>,
}

impl Prepared {
    fn verify(&self) -> Outcome<u64> {
        let actual = (self.execute)(Validation::Verify)?;
        assert_digest(self.expected, actual)?;
        Ok(actual)
    }

    fn measure(&self) -> Outcome<()> { (self.execute)(Validation::Measure).map(drop) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn fingerprint(value: &impl Hash) -> u64 {
    let mut hasher = Xxh3::new();
    value.hash(&mut hasher);
    hasher.finish()
}

fn invariant(message: &'static str) -> io::Error { io::Error::other(message) }

pub fn timing(criterion: &mut Criterion, suite: Suite, peer: &'static str) {
    let mut group = criterion.benchmark_group(suite.name());
    for Case { id, prepare } in suite.cases(peer) {
        let prepared = LazyCell::new(|| {
            let prepared = must(prepare());
            must(prepared.verify());
            prepared
        });
        group.throughput(id.throughput);
        group.bench_function(BenchmarkId::new(id.name, id.scale), |bencher| bencher.iter(|| must(prepared.measure())));
        if let Some(prepared) = LazyCell::get(&prepared) {
            must(prepared.verify());
        }
    }
    group.finish();
}

#[must_use]
pub fn configuration() -> Criterion { Criterion::default().sample_size(20).warm_up_time(Duration::from_millis(250)).measurement_time(Duration::from_secs(1)) }

pub fn allocations(options: &NativeOptions, allocator: &NeverGrowInPlaceAlloc, peer: &'static str) -> Outcome<()> {
    let reports = SUITES
        .into_iter()
        .flat_map(|suite| suite.cases(peer))
        .filter(|case| options.matches(&case.id.full()))
        .map(|Case { id, prepare }| {
            let prepared = prepare()?;
            let expected = prepared.verify()?;
            let samples = core::iter::repeat_with(|| {
                let (result, stats) = allocator.measure(|| prepared.measure())?;
                result?;
                match id.allocation {
                    AllocationGate::Zero => stats.require_zero_alloc()?,
                    AllocationGate::Balanced => {}
                }
                stats.require_no_retained()?;
                Ok(stats)
            })
            .take(NATIVE_SAMPLES)
            .collect::<Outcome<Vec<_>>>()?;
            prepared.verify()?;
            Ok(NativeReport::allocation(&id.full(), expected, &samples)?)
        })
        .collect::<Outcome<Vec<_>>>()?;
    Ok(options.write(&reports)?)
}

pub fn counters(options: &NativeOptions, peer: &'static str) -> Outcome<()> {
    #[cfg(target_os = "macos")]
    rasm_bench::request_interactive_qos()?;
    let reports = SUITES
        .into_iter()
        .flat_map(|suite| suite.cases(peer))
        .filter(|case| options.matches(&case.id.full()))
        .map(|Case { id, prepare }| {
            let prepared = prepare()?;
            let expected = prepared.verify()?;
            let samples = core::iter::repeat_with(|| {
                let (result, stats) = RusageCounters::measure(|| prepared.measure())?;
                result?;
                Ok(stats)
            })
            .take(NATIVE_SAMPLES)
            .collect::<Outcome<Vec<_>>>()?;
            prepared.verify()?;
            Ok(NativeReport::counters(&id.full(), expected, &samples)?)
        })
        .collect::<Outcome<Vec<_>>>()?;
    Ok(options.write(&reports)?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cli;
mod process;
mod telemetry;
