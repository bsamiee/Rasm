use core::fmt::{self, Display};
use core::hint::black_box;
use core::time::Duration;
use std::borrow::Cow;
use std::io;

use criterion::{BatchSize, Bencher, BenchmarkId, Throughput};
use itertools::Itertools as _;
use serde::Serialize;
use tokio::runtime::Runtime;
use validated::Validated;

use crate::error::{Fault, InvalidCase};
use crate::{BenchError, Tally, must};

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) trait Workload {
    fn time(&mut self, bencher: &mut Bencher<'_>);
    fn stage(&mut self) {}
    fn call(&mut self);
    fn check(&mut self) -> Result<u64, Refused>;
    fn discard(&mut self);
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Threads {
    One,
    Pool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Pairing {
    Concurrent,
    Alternating,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Staging {
    Shared,
    PerCall,
}

pub trait Label {
    fn parts(self) -> (Id, Throughput, Option<Allocation>);
}

pub trait Refuse<T> {
    fn or_refuse(self, fact: &'static str) -> Result<T, Refused>;
}

impl<T, E> Refuse<T> for Result<T, E>
where E: Display
{
    fn or_refuse(self, fact: &'static str) -> Result<T, Refused> { self.map_err(|error| Refused::from(format!("{fact}: {error}"))) }
}

impl<T> Refuse<T> for Option<T> {
    fn or_refuse(self, fact: &'static str) -> Result<T, Refused> { self.ok_or_else(|| Refused::from(fact)) }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BYTE_UNITS: [(u32, &str); 5] = [(0, "B"), (10, "KiB"), (20, "MiB"), (30, "GiB"), (40, "TiB")];

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Size {
    Count { count: u64, unit: &'static str },
    Bytes(u64),
    Each { count: u64, unit: &'static str, bytes: u64 },
}

impl Size {
    #[must_use]
    pub const fn new(count: u64, unit: &'static str) -> Self { Self::Count { count, unit } }

    #[must_use]
    pub const fn each(count: u64, unit: &'static str, bytes: u64) -> Self { Self::Each { count, unit, bytes } }
}

impl Display for Size {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match *self {
            Self::Count { count, unit } => write!(f, "{count}-{unit}"),
            Self::Bytes(bytes) => {
                let (shift, unit) = BYTE_UNITS.into_iter().rev().find(|&(shift, _)| bytes != 0 && bytes.trailing_zeros() >= shift).unwrap_or(BYTE_UNITS[0]);
                write!(f, "{}{unit}", bytes >> shift)
            }
            Self::Each { count, unit, bytes } => write!(f, "{}-{}", Self::Count { count, unit }, Self::Bytes(bytes)),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Id {
    pub operation: &'static str,
    pub regime: &'static str,
    pub size: Size,
}

impl Id {
    #[must_use]
    pub const fn new(operation: &'static str, regime: &'static str, size: Size) -> Self { Self { operation, regime, size } }

    pub(crate) fn parameter(self) -> BenchmarkId { BenchmarkId::new(self.regime, self.size) }
}

impl Display for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { write!(f, "{}/{}/{}", self.operation, self.regime, self.size) }
}

impl Label for Id {
    fn parts(self) -> (Id, Throughput, Option<Allocation>) {
        let throughput = match self.size {
            Size::Count { count, .. } => Throughput::Elements(count),
            Size::Bytes(bytes) => Throughput::Bytes(bytes),
            Size::Each { count, bytes, .. } => Throughput::Bytes(count * bytes),
        };
        (self, throughput, None)
    }
}

impl Label for (Id, Throughput) {
    fn parts(self) -> (Id, Throughput, Option<Allocation>) { (self.0, self.1, None) }
}

impl Label for (Id, Allocation) {
    fn parts(self) -> (Id, Throughput, Option<Allocation>) {
        let (id, throughput, _) = self.0.parts();
        (id, throughput, Some(self.1))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Allocation {
    Zero,
    Bounded { blocks: usize, bytes: usize },
    Balanced,
    Retaining { bytes: usize },
}

impl Allocation {
    pub(crate) const fn admits(self, tally: Tally) -> bool {
        match self {
            Self::Zero => tally.alloc_count == 0,
            Self::Bounded { blocks, bytes } => tally.alloc_count <= blocks && tally.alloc_bytes <= bytes,
            Self::Balanced => tally.live_bytes == 0,
            Self::Retaining { bytes } => tally.live_bytes <= bytes,
        }
    }
}

impl Display for Allocation {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match *self {
            Self::Zero => f.write_str("zero allocation"),
            Self::Bounded { blocks, bytes } => write!(f, "at most {blocks} blocks and {bytes} bytes"),
            Self::Balanced => f.write_str("balanced allocation"),
            Self::Retaining { bytes } => write!(f, "at most {bytes} retained bytes"),
        }
    }
}

pub struct Case {
    pub id: Id,
    pub throughput: Throughput,
    pub allocation: Allocation = Allocation::Balanced,
    pub threads: Threads = Threads::One,
    pub pairing: Pairing = Pairing::Alternating,
    pub measurement_time: Option<Duration> = None,
    pub(crate) staging: Staging = Staging::Shared,
    prepare: Box<dyn Fn() -> Result<Box<dyn Workload>, Fault>>,
}

impl Case {
    // --- [CONSTRUCTION]

    fn family<P, L>(
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        staging: Staging,
        prepare: impl Fn(Id, P) -> Result<Box<dyn Workload>, Fault> + Copy + 'static,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
    {
        points.into_iter().map(move |point| {
            let (id, throughput, allocation) = label(point).parts();
            let case = Self { id, throughput, staging, prepare: Box::new(move || prepare(id, point)), .. };
            match allocation {
                Some(allocation) => case.allocating(allocation),
                None => case,
            }
        })
    }

    pub fn new<P, L, I, O>(points: impl IntoIterator<Item = P>, label: fn(P) -> L, input: fn(P) -> I, run: fn(&I) -> O, check: fn(&I, &O) -> Result<u64, Refused>) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        I: 'static,
        O: 'static,
    {
        Self::family(points, label, Staging::Shared, move |_, point| {
            Ok(Box::new(Staged {
                input: input(point),
                ready: None,
                output: None,
                setup: |_| (),
                run: move |subject: &I, (): ()| run(subject),
                check: move |subject: &I, output: O| check(subject, &output),
                batch: BatchSize::SmallInput,
            }))
        })
    }

    pub fn mutating<P, L, I, O>(
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: fn(P) -> I,
        run: fn(&mut I) -> O,
        check: fn(&I, &O) -> Result<u64, Refused>,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        I: Clone + 'static,
        O: 'static,
    {
        Self::family(points, label, Staging::PerCall, move |_, point| {
            Ok(Box::new(Staged {
                input: input(point),
                ready: None,
                output: None,
                setup: I::clone,
                run: move |_: &I, mut staged: I| (run(black_box(&mut staged)), staged),
                check: move |_: &I, (output, staged): (O, I)| check(&staged, &output),
                batch: BatchSize::LargeInput,
            }))
        })
    }

    pub fn stateful<P, L, I, O>(
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: fn(P) -> I,
        run: fn(&mut I) -> O,
        check: fn(&I, &O) -> Result<u64, Refused>,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        I: 'static,
        O: 'static,
    {
        Self::family(points, label, Staging::Shared, move |_, point| Ok(Box::new(Stateful { input: input(point), output: None, run, check })))
    }

    pub fn per_call<P, L, S, R, O>(
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: fn(P) -> S,
        setup: fn(&S) -> R,
        run: fn(&S, R) -> O,
        check: fn(&S, &O) -> Result<u64, Refused>,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        S: 'static,
        R: 'static,
        O: 'static,
    {
        Self::family(points, label, Staging::PerCall, move |_, point| {
            Ok(Box::new(Staged { input: input(point), ready: None, output: None, setup, run, check: move |subject: &S, output: O| check(subject, &output), batch: BatchSize::PerIteration }))
        })
    }

    pub fn consumed_per_call<P, L, S, R, O>(
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: fn(P) -> S,
        setup: fn(&S) -> R,
        run: fn(&S, R) -> O,
        check: fn(&S, O) -> Result<u64, Refused>,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        S: 'static,
        R: 'static,
        O: 'static,
    {
        Self::family(points, label, Staging::PerCall, move |_, point| Ok(Box::new(Staged { input: input(point), ready: None, output: None, setup, run, check, batch: BatchSize::PerIteration })))
    }

    pub fn warm_per_call<P, L, S, M, R, O>(
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: fn(P) -> (S, M),
        setup: fn(&S) -> R,
        run: fn(&mut M, &S, R) -> O,
        check: fn(&S, &O) -> Result<u64, Refused>,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        S: 'static,
        M: 'static,
        R: 'static,
        O: 'static,
    {
        Self::family(points, label, Staging::PerCall, move |_, point| {
            let (input, mut state) = input(point);
            Ok(Box::new(Staged {
                input,
                ready: None,
                output: None,
                setup,
                run: move |subject: &S, ready: R| run(black_box(&mut state), subject, ready),
                check: move |subject: &S, output: O| check(subject, &output),
                batch: BatchSize::PerIteration,
            }))
        })
    }

    pub fn awaited<P, L, I, O, G, F>(
        runtime: fn() -> io::Result<Runtime>,
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: G,
        run: F,
        check: fn(&I, &O) -> Result<u64, Refused>,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        I: 'static,
        O: 'static,
        G: AsyncFn(P) -> Result<I, Refused> + Copy + 'static,
        F: AsyncFn(&I) -> O + Copy + 'static,
    {
        Self::family(points, label, Staging::Shared, move |id, point| {
            let runtime = runtime().map_err(Fault::host(id))?;
            Ok(Box::new(Awaited {
                input: runtime.block_on(input(point)).map_err(|refusal| Fault::Refused { id, refusal })?,
                ready: None,
                output: None,
                setup: |_| (),
                run: async move |subject: &I, (): ()| run(subject).await,
                check,
                batch: BatchSize::SmallInput,
                runtime,
            }))
        })
    }

    pub fn awaited_per_call<P, L, S, R, O, G, F>(
        runtime: fn() -> io::Result<Runtime>,
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: G,
        setup: fn(&S) -> R,
        run: F,
        check: fn(&S, &O) -> Result<u64, Refused>,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        S: 'static,
        R: 'static,
        O: 'static,
        G: AsyncFn(P) -> Result<S, Refused> + Copy + 'static,
        F: AsyncFn(&S, R) -> O + Copy + 'static,
    {
        Self::family(points, label, Staging::PerCall, move |id, point| {
            let runtime = runtime().map_err(Fault::host(id))?;
            Ok(Box::new(Awaited {
                input: runtime.block_on(input(point)).map_err(|refusal| Fault::Refused { id, refusal })?,
                ready: None,
                output: None,
                setup,
                run,
                check,
                batch: BatchSize::PerIteration,
                runtime,
            }))
        })
    }

    #[must_use]
    pub const fn allocating(mut self, allocation: Allocation) -> Self {
        self.allocation = allocation;
        self
    }

    #[must_use]
    pub const fn pooled(mut self) -> Self {
        self.threads = Threads::Pool;
        self.pairing = Pairing::Alternating;
        self
    }

    #[must_use]
    pub const fn concurrent(mut self) -> Self {
        self.pairing = match (self.threads, self.staging) {
            (Threads::One, Staging::Shared) => Pairing::Concurrent,
            (Threads::Pool, Staging::Shared | Staging::PerCall) | (Threads::One, Staging::PerCall) => Pairing::Alternating,
        };
        self
    }

    #[must_use]
    pub const fn measured_for(mut self, measurement_time: Duration) -> Self {
        self.measurement_time = Some(measurement_time);
        self
    }

    // --- [PREPARATION]

    pub(crate) fn prepared(&self) -> Result<Held, BenchError> {
        let mut workload = (self.prepare)()?;
        workload.stage();
        workload.call();
        workload.check().map(|digest| Held { id: self.id, digest, workload }).map_err(|source| Fault::Refused { id: self.id, refusal: source }.into())
    }

    #[track_caller]
    #[must_use]
    pub fn staged(self) -> Held {
        let mut held = must(self.prepared());
        held.workload.stage();
        held
    }

    pub(crate) fn distinct(cases: impl IntoIterator<Item = Self>) -> Result<Vec<Self>, BenchError> {
        let cases = cases.into_iter().collect::<Vec<_>>();
        cases
            .iter()
            .map(|case| case.id)
            .duplicates_by(ToString::to_string)
            .map(|id| Err::<(), _>(BenchError::from(Fault::Case { id, reason: InvalidCase::Repeated })))
            .collect::<Validated<(), _>>()
            .ok()
            .map(|()| cases)
            .map_err(BenchError::from)
    }
}

impl fmt::Debug for Case {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Case")
            .field("id", &self.id)
            .field("throughput", &self.throughput)
            .field("allocation", &self.allocation)
            .field("threads", &self.threads)
            .field("pairing", &self.pairing)
            .field("measurement_time", &self.measurement_time)
            .field("staging", &self.staging)
            .finish_non_exhaustive()
    }
}

pub struct Held {
    pub(crate) id: Id,
    pub(crate) digest: u64,
    pub(crate) workload: Box<dyn Workload>,
}

impl Held {
    pub fn call(&mut self) { self.workload.call() }

    pub(crate) fn verify(&mut self) -> Result<(), BenchError> {
        match self.workload.check() {
            Ok(digest) if digest == self.digest => Ok(()),
            Ok(actual) => Err(Fault::Digest { id: self.id, expected: self.digest, actual }.into()),
            Err(source) => Err(Fault::Refused { id: self.id, refusal: source }.into()),
        }
    }

    pub(crate) fn recheck(&mut self) -> Result<(), BenchError> {
        self.workload.stage();
        self.workload.call();
        self.verify()
    }

    #[track_caller]
    pub fn confirm(mut self) { must(self.verify()) }
}

impl fmt::Debug for Held {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.debug_struct("Held").field("id", &self.id).field("digest", &self.digest).finish_non_exhaustive() }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum Refused {
    #[error("check ran with no output of a call")]
    Uncalled,
    #[error("{fact}")]
    Predicate { fact: Cow<'static, str> },
    #[error("{fact}: {actual} is not within {tolerance} of {expected}")]
    Approximation { fact: &'static str, actual: f64, expected: f64, tolerance: f64 },
}

impl Refused {
    pub fn unless(holds: bool, fact: &'static str) -> Result<(), Self> { holds.ok_or(Self::from(fact)) }

    pub fn near(actual: f64, expected: f64, tolerance: f64, fact: &'static str) -> Result<(), Self> {
        ((actual - expected).abs() <= tolerance).ok_or(Self::Approximation { fact, actual, expected, tolerance })
    }

    pub fn equal<T>(actual: T, expected: T, fact: &'static str) -> Result<(), Self>
    where T: PartialEq + Display {
        (actual == expected).ok_or_else(move || Self::from(format!("{fact}: {actual} in place of {expected}")))
    }

    pub fn joined<E>(fact: &'static str, errors: impl IntoIterator<Item = E>) -> Self
    where E: Display {
        Self::from(format!("{fact}: {}", errors.into_iter().format("; ")))
    }

    pub fn joining<E>(fact: &'static str) -> impl FnOnce(E) -> Self
    where E: IntoIterator<Item: Display> {
        move |errors| Self::joined(fact, errors)
    }
}

impl From<&'static str> for Refused {
    fn from(value: &'static str) -> Self { Self::Predicate { fact: value.into() } }
}

impl From<String> for Refused {
    fn from(value: String) -> Self { Self::Predicate { fact: value.into() } }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct Staged<S, R, O, F, C> {
    input: S,
    ready: Option<R>,
    output: Option<O>,
    setup: fn(&S) -> R,
    run: F,
    check: C,
    batch: BatchSize,
}

impl<S, R, O, F, C> Workload for Staged<S, R, O, F, C>
where
    F: FnMut(&S, R) -> O,
    C: Fn(&S, O) -> Result<u64, Refused>,
{
    fn time(&mut self, bencher: &mut Bencher<'_>) { bencher.iter_batched(|| (self.setup)(&self.input), |staged| (self.run)(black_box(&self.input), staged), self.batch) }

    fn stage(&mut self) { self.ready = Some((self.setup)(&self.input)) }

    fn call(&mut self) { self.output = Some((self.run)(black_box(&self.input), self.ready.take().unwrap_or_else(|| (self.setup)(&self.input)))) }

    fn check(&mut self) -> Result<u64, Refused> { self.output.take().ok_or(Refused::Uncalled).and_then(|output| (self.check)(&self.input, output)) }

    fn discard(&mut self) { self.output = None }
}

struct Stateful<I, O> {
    input: I,
    output: Option<O>,
    run: fn(&mut I) -> O,
    check: fn(&I, &O) -> Result<u64, Refused>,
}

impl<I, O> Workload for Stateful<I, O> {
    fn time(&mut self, bencher: &mut Bencher<'_>) { bencher.iter_with_large_drop(|| (self.run)(black_box(&mut self.input))) }

    fn call(&mut self) { self.output = Some((self.run)(black_box(&mut self.input))) }

    fn check(&mut self) -> Result<u64, Refused> { self.output.take().ok_or(Refused::Uncalled).and_then(|output| (self.check)(&self.input, &output)) }

    fn discard(&mut self) { self.output = None }
}

struct Awaited<S, R, O, F> {
    input: S,
    ready: Option<R>,
    output: Option<O>,
    setup: fn(&S) -> R,
    run: F,
    check: fn(&S, &O) -> Result<u64, Refused>,
    batch: BatchSize,
    runtime: Runtime,
}

impl<S, R, O, F> Workload for Awaited<S, R, O, F>
where F: AsyncFn(&S, R) -> O
{
    fn time(&mut self, bencher: &mut Bencher<'_>) { bencher.to_async(&self.runtime).iter_batched(|| (self.setup)(&self.input), |staged| (self.run)(black_box(&self.input), staged), self.batch) }

    fn stage(&mut self) {
        let _entered = self.runtime.enter();
        self.ready = Some((self.setup)(&self.input))
    }

    fn call(&mut self) {
        let staged = self.ready.take().unwrap_or_else(|| (self.setup)(&self.input));
        self.output = Some(self.runtime.block_on((self.run)(black_box(&self.input), staged)))
    }

    fn check(&mut self) -> Result<u64, Refused> { self.output.take().ok_or(Refused::Uncalled).and_then(|output| (self.check)(&self.input, &output)) }

    fn discard(&mut self) { self.output = None }
}
