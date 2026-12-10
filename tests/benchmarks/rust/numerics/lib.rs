#![feature(default_field_values)]

use core::error::Error;
use core::hint::black_box;
use std::alloc::System;

use clap::Parser as _;
use criterion::{Criterion, Throughput};
use rasm_bench::{CountingAlloc, NativeOptions, NativeReport, RusageCounters, Xxh3, must};

// --- [TYPES] ---------------------------------------------------------------------------

type Outcome<T> = Result<T, Box<dyn Error>>;

#[derive(Debug, Clone, Copy)]
pub enum Domain {
    NumericalAnalysis,
    Optimization,
    Regression,
    SignalProcessing,
    Stats,
    DynamicSimulation,
}

impl Domain {
    const ALL: [Self; 6] = [Self::NumericalAnalysis, Self::Optimization, Self::Regression, Self::SignalProcessing, Self::Stats, Self::DynamicSimulation];

    const fn name(self) -> &'static str {
        match self {
            Self::NumericalAnalysis => "numerical_analysis",
            Self::Optimization => "optimization",
            Self::Regression => "regression",
            Self::SignalProcessing => "signal_processing",
            Self::Stats => "stats",
            Self::DynamicSimulation => "dynamic_simulation",
        }
    }

    fn cases(self) -> Vec<Case> {
        match self {
            Self::NumericalAnalysis => numerical_analysis::cases(),
            Self::Optimization => optimization::cases(),
            Self::Regression => regression::cases(),
            Self::SignalProcessing => signal_processing::cases(),
            Self::Stats => stats::cases(),
            Self::DynamicSimulation => dynamic_simulation::cases(),
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub enum HotPath {
    FftRadix2,
    FftMixed,
    LumpedRhs,
}

impl HotPath {
    pub const ALL: [Self; 3] = [Self::FftRadix2, Self::FftMixed, Self::LumpedRhs];

    fn case(self) -> (Domain, Case) {
        match self {
            Self::FftRadix2 => (Domain::SignalProcessing, signal_processing::fft_case("radix-2", 1024)),
            Self::FftMixed => (Domain::SignalProcessing, signal_processing::fft_case("mixed", 15_000)),
            Self::LumpedRhs => (Domain::DynamicSimulation, dynamic_simulation::rhs_samples(168)),
        }
    }

    #[must_use]
    pub fn name(self) -> String {
        let (domain, case) = self.case();
        format!("{}/{}", domain.name(), case.name)
    }

    pub fn prepare(self) -> impl FnMut() {
        #[cfg(target_os = "macos")]
        must(rasm_bench::request_interactive_qos());
        let (_, mut case) = self.case();
        _ = black_box(must(case.verify()));
        move || must(case.run())
    }
}

#[derive(Clone, Copy)]
enum Mode {
    Verify,
    Measure,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE_SAMPLES: usize = 10;

// --- [MODELS] --------------------------------------------------------------------------

pub(crate) struct Case {
    name: String,
    elements: u64,
    zero_alloc: bool,
    execute: Box<dyn FnMut(Mode) -> Outcome<u64>>,
}

impl Case {
    pub(crate) fn new<S, T>(name: String, elements: u64, mut state: S, mut run: impl FnMut(&mut S) -> Outcome<T> + 'static, verify: impl Fn(&S, &T) -> Outcome<u64> + 'static) -> Self
    where
        S: 'static,
        T: 'static,
    {
        Self {
            name,
            elements,
            zero_alloc: false,
            execute: Box::new(move |mode| {
                let output = black_box(run(black_box(&mut state))?);
                _ = black_box(&state);
                match mode {
                    Mode::Verify => verify(&state, &output),
                    Mode::Measure => Ok(0),
                }
            }),
        }
    }

    pub(crate) fn zero_alloc(self) -> Self { Self { zero_alloc: true, ..self } }

    fn verify(&mut self) -> Outcome<u64> { (self.execute)(Mode::Verify) }

    fn run(&mut self) -> Outcome<()> { (self.execute)(Mode::Measure).map(|_| ()) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn require(condition: bool, detail: &'static str) -> Outcome<()> { condition.then_some(()).ok_or_else(|| detail.into()) }

pub(crate) fn digest_values(values: impl IntoIterator<Item = f64>) -> u64 {
    let mut hash = Xxh3::new();
    for value in values {
        hash.update(&value.to_le_bytes());
    }
    hash.digest()
}

fn native_cases(options: &NativeOptions, measure: impl Fn(&str, u64, &mut Case) -> Outcome<NativeReport>) -> Outcome<Vec<NativeReport>> {
    Domain::ALL
        .into_iter()
        .flat_map(|domain| domain.cases().into_iter().map(move |case| (format!("{}/{}", domain.name(), case.name), case)))
        .filter(|(name, _)| options.matches(name))
        .map(|(name, mut case)| {
            let digest = case.verify()?;
            measure(&name, digest, &mut case)
        })
        .collect()
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[path = "workloads/dynamic_simulation.rs"]
mod dynamic_simulation;
#[path = "workloads/numerical_analysis.rs"]
mod numerical_analysis;
#[path = "workloads/optimization.rs"]
mod optimization;
#[path = "workloads/regression.rs"]
mod regression;
#[path = "workloads/signal_processing.rs"]
mod signal_processing;
#[path = "workloads/stats.rs"]
mod stats;

pub fn timing(domain: Domain) {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let mut criterion = Criterion::default().configure_from_args();
    let mut group = criterion.benchmark_group(domain.name());
    group.sample_size(10);
    for mut case in domain.cases() {
        group.throughput(Throughput::Elements(case.elements));
        let name = case.name.clone();
        let mut verified = false;
        group.bench_function(name, |bencher| {
            if !verified {
                _ = black_box(must(case.verify()));
                verified = true;
            }
            bencher.iter(|| must(case.run()));
        });
    }
    group.finish();
    criterion.final_summary();
}

pub fn allocations(allocator: &CountingAlloc<System, true>) {
    let options = NativeOptions::parse();
    let reports = must(native_cases(&options, |name, digest, case| {
        let samples = core::iter::repeat_with(|| {
            let (outcome, sample) = allocator.measure(|| case.run())?;
            outcome?;
            sample.require_no_retained()?;
            if case.zero_alloc {
                sample.require_zero_alloc()?;
            }
            Ok(sample)
        })
        .take(NATIVE_SAMPLES)
        .collect::<Outcome<Vec<_>>>()?;
        Ok(NativeReport::allocation(name, digest, &samples)?)
    }));
    must(options.write(&reports));
}

pub fn counters() {
    let options = NativeOptions::parse();
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let reports = must(native_cases(&options, |name, digest, case| {
        let samples = core::iter::repeat_with(|| {
            let (outcome, sample) = RusageCounters::measure(|| case.run())?;
            outcome?;
            Ok(sample)
        })
        .take(NATIVE_SAMPLES)
        .collect::<Outcome<Vec<_>>>()?;
        Ok(NativeReport::counters(name, digest, &samples)?)
    }));
    must(options.write(&reports));
}
