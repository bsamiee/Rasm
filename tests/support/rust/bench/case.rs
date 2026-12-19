use core::cell::LazyCell;
use core::fmt::{self, Display};
use core::hint::black_box;
use core::time::Duration;
use std::io;

use criterion::measurement::WallTime;
use criterion::{BatchSize, Bencher, BenchmarkGroup, BenchmarkId, Throughput};
use itertools::Itertools as _;
use serde::Serialize;
use tokio::runtime::Runtime;
use validated::Validated;

use crate::errors::Fault;
use crate::{BenchError, Refused, must};

// --- [TYPES] ---------------------------------------------------------------------------

trait Workload {
    fn time(&mut self, bencher: &mut Bencher<'_>);
    fn stage(&mut self);
    fn call(&mut self);
    fn digest(&mut self) -> Result<u64, Refused>;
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
    prepare: Box<dyn FnOnce(Id) -> Result<Held, BenchError>>,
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
            let prepare = Box::new(move |case_id| -> Result<Held, BenchError> {
                let mut workload = prepare(case_id, point)?;
                workload.stage();
                workload.call();
                let digest = workload.digest().map_err(|refusal| Fault::Refused { id: case_id, refusal })?;
                Ok(Held { id: case_id, digest, workload: Box::new(workload) })
            });
            Self { id, throughput, prepare, .. }
        })
    }

    fn batched<P, L, S, M, R, O>(
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: impl Fn(P) -> (S, M) + Copy + 'static,
        setup: fn(&S) -> R,
        run: impl FnMut(&S, &mut M, R) -> O + Copy + 'static,
        check: impl Fn(&S, &M, O) -> Result<u64, Refused> + Copy + 'static,
        batch: BatchSize,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        S: 'static,
        M: 'static,
        R: 'static,
        O: 'static,
    {
        Self::family(points, label, move |_, point| Ok(Staged::new(input(point), setup, run, check, batch, ())))
    }

    pub fn new<P, L, I, O>(points: impl IntoIterator<Item = P>, label: fn(P) -> L, input: fn(P) -> I, run: fn(&I) -> O, check: fn(&I, &O) -> Result<u64, Refused>) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        I: 'static,
        O: 'static,
    {
        Self::batched(points, label, move |point| (input(point), ()), |_| (), move |subject, (), ()| run(black_box(subject)), move |subject, (), output| check(subject, &output), BatchSize::SmallInput)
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
            move |point| (input(point), ()),
            I::clone,
            move |_, (), mut staged| (run(black_box(&mut staged)), staged),
            move |_, (), (output, staged)| check(&staged, &output),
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
        Self::batched(points, label, move |point| ((), input(point)), |()| (), move |(), state, ()| run(black_box(state)), move |(), state, output| check(state, &output), BatchSize::SmallInput)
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
        Self::consumed_per_call(points, label, input, setup, run, move |subject, output| check(subject, &output))
    }

    pub fn consumed_per_call<P, L, S, R, O>(
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: fn(P) -> S,
        setup: fn(&S) -> R,
        run: fn(&S, R) -> O,
        check: impl Fn(&S, O) -> Result<u64, Refused> + Copy + 'static,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        S: 'static,
        R: 'static,
        O: 'static,
    {
        Self::batched(
            points,
            label,
            move |point| (input(point), ()),
            setup,
            move |subject, (), ready| run(black_box(subject), ready),
            move |subject, (), output| check(subject, output),
            BatchSize::PerIteration,
        )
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
            input,
            setup,
            move |subject, state, ready| run(black_box(state), black_box(subject), ready),
            move |subject, _, output| check(subject, &output),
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
            let subject = engine.block_on(async { input(point).await }).map_err(|refusal| Fault::Refused { id, refusal })?;
            Ok(Staged::new((subject, ()), setup, run, move |subject, (), output| check(subject, &output), batch, engine))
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

    pub(crate) fn prepared(self) -> Result<Held, BenchError> { (self.prepare)(self.id) }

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
            .map(|(_, case)| Err::<(), _>(BenchError::from(Fault::Repeated { id: case.id })))
            .collect::<Validated<(), _>>()
            .ok()
            .map(|()| cases)
            .map_err(BenchError::from)
    }

    pub(crate) fn time(self, group: &mut BenchmarkGroup<'_, WallTime>) -> Result<(), BenchError> {
        let mut prepared = LazyCell::new(|| (self.prepare)(self.id));
        group.throughput(self.throughput).bench_function(BenchmarkId::new(self.id.regime, self.id.size), |bencher| match LazyCell::force_mut(&mut prepared) {
            Ok(held) => held.workload.time(bencher),
            Err(_) => bencher.iter(|| ()),
        });
        LazyCell::into_inner(prepared).ok().transpose()?.map_or(Ok(()), |mut held| held.recheck())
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
    workload: Box<dyn Workload>,
}

impl Held {
    pub fn call(&mut self) { self.workload.call() }

    fn verify(&mut self) -> Result<(), BenchError> {
        match self.workload.digest().map_err(|refusal| Fault::Refused { id: self.id, refusal })? {
            digest if digest == self.digest => Ok(()),
            actual => Err(Fault::Digest { id: self.id, expected: self.digest, actual }.into()),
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

// --- [SERVICES] ------------------------------------------------------------------------

struct Staged<S, M, R, O, F, C, E> {
    input: S,
    state: M,
    ready: Option<R>,
    output: Option<O>,
    setup: fn(&S) -> R,
    run: F,
    check: C,
    batch: BatchSize,
    engine: E,
}

impl<S, M, R, O, F, C, E> Staged<S, M, R, O, F, C, E>
where C: Fn(&S, &M, O) -> Result<u64, Refused>
{
    fn new((input, state): (S, M), setup: fn(&S) -> R, run: F, check: C, batch: BatchSize, engine: E) -> Self { Self { input, state, ready: None, output: None, setup, run, check, batch, engine } }

    fn inspect(&mut self) -> Result<u64, Refused> { (self.check)(&self.input, &self.state, self.output.take().ok_or(Refused::Uncalled)?) }
}

impl<S, M, R, O, F, C> Workload for Staged<S, M, R, O, F, C, ()>
where
    F: FnMut(&S, &mut M, R) -> O,
    C: Fn(&S, &M, O) -> Result<u64, Refused>,
{
    fn time(&mut self, bencher: &mut Bencher<'_>) { bencher.iter_batched(|| (self.setup)(&self.input), |staged| (self.run)(&self.input, &mut self.state, staged), self.batch) }

    fn stage(&mut self) { self.ready = Some((self.setup)(&self.input)) }

    fn call(&mut self) {
        let staged = self.ready.take().unwrap_or_else(|| (self.setup)(&self.input));
        self.output = Some((self.run)(&self.input, &mut self.state, staged));
    }

    fn digest(&mut self) -> Result<u64, Refused> { self.inspect() }
}

impl<S, R, O, F, C> Workload for Staged<S, (), R, O, F, C, Runtime>
where
    F: AsyncFn(&S, R) -> O,
    C: Fn(&S, &(), O) -> Result<u64, Refused>,
{
    fn time(&mut self, bencher: &mut Bencher<'_>) { bencher.to_async(&self.engine).iter_batched(|| (self.setup)(&self.input), |staged| (self.run)(black_box(&self.input), staged), self.batch) }

    fn stage(&mut self) {
        let _entered = self.engine.enter();
        self.ready = Some((self.setup)(&self.input))
    }

    fn call(&mut self) {
        let Self { input, ready, output, setup, run, engine, .. } = self;
        *output = Some(engine.block_on(async {
            let staged = ready.take().unwrap_or_else(|| setup(input));
            run(black_box(input), staged).await
        }));
    }

    fn digest(&mut self) -> Result<u64, Refused> { self.inspect() }
}
