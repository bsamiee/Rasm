use core::cell::LazyCell;
use core::hint::black_box;
use core::time::Duration;
use core::{fmt, mem};
use std::io;

use criterion::measurement::WallTime;
use criterion::{BatchSize, Bencher, BenchmarkGroup, BenchmarkId, Throughput};
use itertools::Itertools as _;
use serde::Serialize;
use tokio::runtime::Runtime;
use validated::Validated;

use crate::errors::Fault;
use crate::{BenchError, Id, Label, Refused, must};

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

pub struct Case {
    pub id: Id,
    pub throughput: Throughput,
    pub threads: Threads = Threads::One,
    pub measurement_time: Option<Duration> = None,
    prepare: Box<dyn FnOnce(Id) -> Result<Held, BenchError>>,
}

impl Case {
    // --- [CONSTRUCTION]

    fn family<P, L, W>(points: impl IntoIterator<Item = P>, label: fn(P) -> L, prepare: impl Fn(Id, P) -> Result<W, Fault> + Clone + 'static) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        W: Workload + 'static,
    {
        points.into_iter().map(move |point| {
            let (id, throughput) = label(point).parts();
            let prepare = prepare.clone();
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
        input: impl Fn(P) -> (S, M) + Clone + 'static,
        setup: impl Fn(&S) -> R + Clone + 'static,
        run: impl FnMut(&S, &mut M, R) -> O + Clone + 'static,
        check: impl Fn(&(S, M), O) -> Result<u64, Refused> + Clone + 'static,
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
        Self::family(points, label, move |_, point| {
            Ok(Staged::new(
                input(point),
                (setup.clone(), run.clone()),
                |(subject, _), (setup, _)| setup(subject),
                |(subject, state), ready, (_, run)| run(subject, state, ready),
                check.clone(),
                move |bencher, (subject, state), (setup, run)| {
                    let subject = &*subject;
                    bencher.iter_batched(|| setup(subject), |ready| run(subject, state, ready), batch);
                },
            ))
        })
    }

    pub fn new<P, L, I, O>(points: impl IntoIterator<Item = P>, label: fn(P) -> L, input: fn(P) -> I, run: fn(&I) -> O, check: fn(&I, &O) -> Result<u64, Refused>) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        I: 'static,
        O: 'static,
    {
        Self::batched(
            points,
            label,
            move |point| (input(point), ()),
            |_| (),
            move |subject, (), ()| run(black_box(subject)),
            move |(subject, ()), output| check(subject, &output),
            BatchSize::SmallInput,
        )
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
        Self::family(points, label, move |_, point| {
            Ok(Staged::new(
                input(point),
                run,
                |fixture, _| fixture.clone(),
                |_, mut ready, run| (run(black_box(&mut ready)), ready),
                move |_, (output, ready)| check(&ready, &output),
                |bencher, fixture, run| {
                    bencher.iter_batched_ref(|| fixture.clone(), |ready| run(black_box(ready)), BatchSize::LargeInput);
                },
            ))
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
        Self::batched(points, label, move |point| ((), input(point)), |()| (), move |(), state, ()| run(black_box(state)), move |((), state), output| check(state, &output), BatchSize::SmallInput)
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
        check: impl Fn(&S, O) -> Result<u64, Refused> + Clone + 'static,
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
            move |(subject, ()), output| check(subject, output),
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
            move |(subject, _), output| check(subject, &output),
            BatchSize::PerIteration,
        )
    }

    pub fn awaited<P, L, I, O>(
        runtime: fn() -> io::Result<Runtime>,
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: impl AsyncFn(P) -> Result<I, Refused> + Clone + 'static,
        run: impl AsyncFn(&I) -> O + Clone + 'static,
        check: fn(&I, &O) -> Result<u64, Refused>,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        I: 'static,
        O: 'static,
    {
        Self::asynchronous(runtime, points, label, input, |_| (), async move |subject: &I, ()| run(subject).await, check, BatchSize::SmallInput)
    }

    pub fn awaited_per_call<P, L, S, R, O>(
        runtime: fn() -> io::Result<Runtime>,
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: impl AsyncFn(P) -> Result<S, Refused> + Clone + 'static,
        setup: fn(&S) -> R,
        run: impl AsyncFn(&S, R) -> O + Clone + 'static,
        check: fn(&S, &O) -> Result<u64, Refused>,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        S: 'static,
        R: 'static,
        O: 'static,
    {
        Self::asynchronous(runtime, points, label, input, setup, run, check, BatchSize::PerIteration)
    }

    fn asynchronous<P, L, S, R, O, F>(
        runtime: fn() -> io::Result<Runtime>,
        points: impl IntoIterator<Item = P>,
        label: fn(P) -> L,
        input: impl AsyncFn(P) -> Result<S, Refused> + Clone + 'static,
        setup: fn(&S) -> R,
        run: F,
        check: fn(&S, &O) -> Result<u64, Refused>,
        batch: BatchSize,
    ) -> impl Iterator<Item = Self>
    where
        P: Copy + 'static,
        L: Label,
        S: 'static,
        R: 'static,
        O: 'static,
        F: AsyncFn(&S, R) -> O + Clone + 'static,
    {
        Self::family(points, label, move |id, point| {
            let engine = runtime().map_err(Fault::host(id))?;
            let subject = engine.block_on(async { input(point).await }).map_err(|refusal| Fault::Refused { id, refusal })?;
            Ok(Staged::new(
                (subject, engine),
                (setup, run.clone()),
                |(subject, engine), (setup, _)| {
                    let _entered = engine.enter();
                    setup(subject)
                },
                |(subject, engine), ready, (_, run)| engine.block_on(async { run(black_box(subject), ready).await }),
                move |(subject, _), output| check(subject, &output),
                move |bencher, (subject, engine), (setup, run)| {
                    let subject = &*subject;
                    bencher.to_async(&*engine).iter_batched(|| setup(subject), |ready| run(black_box(subject), ready), batch);
                },
            ))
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

    pub fn catalog(cases: impl IntoIterator<Item = Self>) -> Result<Vec<(String, Self)>, BenchError> {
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

enum Trial<R, O> {
    Empty,
    Ready(R),
    Output(O),
}

struct Staged<I, R, O, F, A, U, C, T> {
    trial: Trial<R, O>,
    routine: F,
    setup: A,
    call: U,
    check: C,
    time: T,
    fixture: I,
}

impl<I, R, O, F, A, U, C, T> Staged<I, R, O, F, A, U, C, T>
where
    A: Fn(&I, &F) -> R,
    U: Fn(&mut I, R, &mut F) -> O,
    C: Fn(&I, O) -> Result<u64, Refused>,
    T: Fn(&mut Bencher<'_>, &mut I, &mut F),
{
    fn new(fixture: I, routine: F, setup: A, call: U, check: C, time: T) -> Self { Self { trial: Trial::Empty, routine, setup, call, check, time, fixture } }
}

impl<I, R, O, F, A, U, C, T> Workload for Staged<I, R, O, F, A, U, C, T>
where
    A: Fn(&I, &F) -> R,
    U: Fn(&mut I, R, &mut F) -> O,
    C: Fn(&I, O) -> Result<u64, Refused>,
    T: Fn(&mut Bencher<'_>, &mut I, &mut F),
{
    fn time(&mut self, bencher: &mut Bencher<'_>) { (self.time)(bencher, &mut self.fixture, &mut self.routine) }

    fn stage(&mut self) { self.trial = Trial::Ready((self.setup)(&self.fixture, &self.routine)) }

    fn call(&mut self) {
        let ready = match mem::replace(&mut self.trial, Trial::Empty) {
            Trial::Ready(ready) => ready,
            Trial::Empty | Trial::Output(_) => (self.setup)(&self.fixture, &self.routine),
        };
        self.trial = Trial::Output((self.call)(&mut self.fixture, ready, &mut self.routine));
    }

    fn digest(&mut self) -> Result<u64, Refused> {
        match mem::replace(&mut self.trial, Trial::Empty) {
            Trial::Output(output) => (self.check)(&self.fixture, output),
            pending @ (Trial::Empty | Trial::Ready(_)) => {
                self.trial = pending;
                Err(Refused::Uncalled)
            }
        }
    }
}
