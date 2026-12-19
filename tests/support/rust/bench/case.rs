use core::fmt::{self, Display};
use core::hint::black_box;
use core::time::Duration;
use std::borrow::Cow;
use std::io;

use criterion::{BatchSize, Bencher, Throughput};
use itertools::Itertools as _;
use serde::Serialize;
use tokio::runtime::Runtime;
use validated::Validated;

use crate::error::{Fault, InvalidCase};
use crate::{BenchError, must};

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) trait Workload {
    fn time(&mut self, bencher: &mut Bencher<'_>);
    fn stage(&mut self) {}
    fn call(&mut self);
    fn check(&mut self) -> Result<u64, Refused>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Threads {
    One,
    Pool,
}

pub trait Label {
    fn parts(self) -> (Id, Throughput);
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
}

impl Display for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { write!(f, "{}/{}/{}", self.operation, self.regime, self.size) }
}

impl Label for Id {
    fn parts(self) -> (Id, Throughput) {
        let throughput = match self.size {
            Size::Count { count, .. } => Throughput::Elements(count),
            Size::Bytes(bytes) => Throughput::Bytes(bytes),
            Size::Each { count, bytes, .. } => Throughput::Bytes(count * bytes),
        };
        (self, throughput)
    }
}

impl Label for (Id, Throughput) {
    fn parts(self) -> (Id, Throughput) { self }
}

pub struct Case {
    pub id: Id,
    pub throughput: Throughput,
    pub threads: Threads = Threads::One,
    pub measurement_time: Option<Duration> = None,
    prepare: Box<dyn Fn() -> Result<Box<dyn Workload>, Fault>>,
}

impl Case {
    // --- [CONSTRUCTION]

    fn family<P, L, W>(points: impl IntoIterator<Item = P>, label: fn(P) -> L, prepare: impl Fn(Id, P) -> Result<W, Fault> + Copy + 'static) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        W: Workload + 'static,
    {
        points.into_iter().map(move |point| {
            let (id, throughput) = label(point).parts();
            Self { id, throughput, prepare: Box::new(move || Ok(Box::new(prepare(id, point)?))), .. }
        })
    }

    fn batched<P, L, S, R, O, F>(
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        prepare: impl Fn(P) -> (S, F) + Copy + 'static,
        setup: fn(&S) -> R,
        check: impl Fn(&S, O) -> Result<u64, Refused> + Copy + 'static,
        batch: BatchSize,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        S: 'static,
        R: 'static,
        O: 'static,
        F: FnMut(&S, R) -> O + 'static,
    {
        Self::family(points, label, move |_, point| {
            let (input, run) = prepare(point);
            Ok(Staged::new(input, setup, run, check, batch, ()))
        })
    }

    pub fn new<P, L, I, O>(points: impl IntoIterator<Item = P>, label: fn(P) -> L, input: fn(P) -> I, run: fn(&I) -> O, check: fn(&I, &O) -> Result<u64, Refused>) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        I: 'static,
        O: 'static,
    {
        Self::batched(points, label, move |point| (input(point), move |subject: &I, ()| run(subject)), |_| (), move |subject, output| check(subject, &output), BatchSize::SmallInput)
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
        Self::batched(
            points,
            label,
            move |point| (input(point), move |_: &I, mut staged: I| (run(black_box(&mut staged)), staged)),
            I::clone,
            move |_, (output, staged)| check(&staged, &output),
            BatchSize::LargeInput,
        )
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
        Self::family(points, label, move |_, point| Ok(Stateful { input: input(point), output: None, run, check }))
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
        Self::batched(points, label, move |point| (input(point), run), setup, move |subject, output| check(subject, &output), BatchSize::PerIteration)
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
        Self::batched(points, label, move |point| (input(point), run), setup, check, BatchSize::PerIteration)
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
        Self::batched(
            points,
            label,
            move |point| {
                let (fixture, mut state) = input(point);
                (fixture, move |subject: &S, ready: R| run(black_box(&mut state), subject, ready))
            },
            setup,
            move |subject, output| check(subject, &output),
            BatchSize::PerIteration,
        )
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
        Self::asynchronous(runtime, points, label, input, |_| (), async move |subject: &I, ()| run(subject).await, check, BatchSize::SmallInput)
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
        Self::asynchronous(runtime, points, label, input, setup, run, check, BatchSize::PerIteration)
    }

    fn asynchronous<P, L, S, R, O>(
        runtime: fn() -> io::Result<Runtime>,
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: impl AsyncFn(P) -> Result<S, Refused> + Copy + 'static,
        setup: fn(&S) -> R,
        run: impl AsyncFn(&S, R) -> O + Copy + 'static,
        check: fn(&S, &O) -> Result<u64, Refused>,
        batch: BatchSize,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        S: 'static,
        R: 'static,
        O: 'static,
    {
        Self::family(points, label, move |id, point| {
            let engine = runtime().map_err(Fault::host(id))?;
            Ok(Staged::new(engine.block_on(input(point)).map_err(|refusal| Fault::Refused { id, refusal })?, setup, run, move |subject: &S, output| check(subject, &output), batch, engine))
        })
    }

    #[must_use]
    pub const fn pooled(mut self) -> Self {
        self.threads = Threads::Pool;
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

    pub(crate) fn distinct(cases: impl IntoIterator<Item = Self>) -> Result<Vec<(String, Self)>, BenchError> {
        let cases = cases.into_iter().map(|case| (case.id.to_string(), case)).collect::<Vec<_>>();
        cases
            .iter()
            .duplicates_by(|(name, _)| name)
            .map(|(_, case)| Err::<(), _>(BenchError::from(Fault::Case { id: case.id, reason: InvalidCase::Repeated })))
            .collect::<Validated<(), _>>()
            .ok()
            .map(|()| cases)
            .map_err(BenchError::from)
    }
}

impl fmt::Debug for Case {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Case").field("id", &self.id).field("throughput", &self.throughput).field("threads", &self.threads).field("measurement_time", &self.measurement_time).finish_non_exhaustive()
    }
}

pub struct Held {
    id: Id,
    pub(crate) digest: u64,
    pub(crate) workload: Box<dyn Workload>,
}

impl Held {
    pub fn call(&mut self) { self.workload.call() }

    fn verify(&mut self) -> Result<(), BenchError> {
        match self.workload.check() {
            Ok(digest) if digest == self.digest => Ok(()),
            Ok(actual) => Err(Fault::Digest { id: self.id, expected: self.digest, actual }.into()),
            Err(source) => Err(Fault::Refused { id: self.id, refusal: source }.into()),
        }
    }

    pub(crate) fn recheck(&mut self) -> Result<(), BenchError> {
        self.sample(|_, held| {
            held.call();
            Ok(())
        })
    }

    pub(crate) fn sample<T>(&mut self, measure: impl FnOnce(Id, &mut Self) -> Result<T, BenchError>) -> Result<T, BenchError> {
        self.workload.stage();
        let measured = measure(self.id, self)?;
        self.verify().map(|()| measured)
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

struct Staged<S, E, R, O, F, C> {
    input: S,
    ready: Option<R>,
    output: Option<O>,
    setup: fn(&S) -> R,
    run: F,
    check: C,
    batch: BatchSize,
    engine: E,
}

impl<S, E, R, O, F, C> Staged<S, E, R, O, F, C>
where C: Fn(&S, O) -> Result<u64, Refused>
{
    fn new(input: S, setup: fn(&S) -> R, run: F, check: C, batch: BatchSize, engine: E) -> Self { Self { input, ready: None, output: None, setup, run, check, batch, engine } }

    fn invoke(&mut self, run: impl FnOnce(&mut F, &S, &mut E, R) -> O) {
        let staged = self.ready.take().unwrap_or_else(|| (self.setup)(&self.input));
        self.output = Some(run(&mut self.run, black_box(&self.input), &mut self.engine, staged));
    }

    fn inspect(&mut self) -> Result<u64, Refused> { self.output.take().ok_or(Refused::Uncalled).and_then(|output| (self.check)(&self.input, output)) }
}

impl<S, R, O, F, C> Workload for Staged<S, (), R, O, F, C>
where
    F: FnMut(&S, R) -> O,
    C: Fn(&S, O) -> Result<u64, Refused>,
{
    fn time(&mut self, bencher: &mut Bencher<'_>) { bencher.iter_batched(|| (self.setup)(&self.input), |staged| (self.run)(black_box(&self.input), staged), self.batch) }

    fn stage(&mut self) { self.ready = Some((self.setup)(&self.input)) }

    fn call(&mut self) { self.invoke(|run, input, (), staged| run(input, staged)) }

    fn check(&mut self) -> Result<u64, Refused> { self.inspect() }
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
}

impl<S, R, O, F, C> Workload for Staged<S, Runtime, R, O, F, C>
where
    F: AsyncFn(&S, R) -> O,
    C: Fn(&S, O) -> Result<u64, Refused>,
{
    fn time(&mut self, bencher: &mut Bencher<'_>) { bencher.to_async(&self.engine).iter_batched(|| (self.setup)(&self.input), |staged| (self.run)(black_box(&self.input), staged), self.batch) }

    fn stage(&mut self) {
        let _entered = self.engine.enter();
        self.ready = Some((self.setup)(&self.input))
    }

    fn call(&mut self) { self.invoke(|run, input, runtime, staged| runtime.block_on(run(input, staged))) }

    fn check(&mut self) -> Result<u64, Refused> { self.inspect() }
}
