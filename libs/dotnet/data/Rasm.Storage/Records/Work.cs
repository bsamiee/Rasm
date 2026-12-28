using System.ComponentModel;
using System.Diagnostics;
using NodaTime;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum WorkStatus {
    Ready,
    Leased,
    Completed,
    DeadLettered,
    Cancelled,
}

public enum LeaseOutcome {
    Applied,
    Busy,
    Cancelled,
    Lost,
}

public sealed record DeliveryToken(long Fence, Guid Token);

public sealed record WorkerId(string Host, int ProcessId, Instant ProcessStart) {
    private static readonly Lazy<WorkerId> s_identity = new(static () => {
        using Process self = Process.GetCurrentProcess();
        return new WorkerId(Environment.MachineName, self.Id, Started(self));
    });

    public static IO<WorkerId> Current { get; } = IO.lift(static () => s_identity.Value);

    public bool IsCurrent() => this == s_identity.Value;

    public IO<bool> IsLocalAlive()
        => from local in IO.lift(static () => Environment.MachineName)
           from _ in guard<Error>(string.Equals(Host, local, StringComparison.OrdinalIgnoreCase), () => Fault.Of(StorageReason.Invalid, (Worker: this, Local: local)))
           from alive in use(() => Process.GetProcessById(ProcessId)).Map(process => Started(process) == ProcessStart).Bracket()
               | @catch(static error => error.HasException<ArgumentException>() || error.HasException<InvalidOperationException>(), static _ => IO.pure(value: false))
           select alive;

    private static Instant Started(Process process) => process.StartTime.ToUniversalTime().ToInstant();
}

public sealed record WorkItem<TData, TCheckpoint>(Guid Id, string Partition, WorkStatus Status, TData Data, Option<TCheckpoint> Checkpoint, Option<WorkerId> Owner,
    Option<Instant> HeartbeatAt, int Attempts, int MaxAttempts, int Priority, Instant VisibleAt, Instant UpdatedAt, Option<string> Detail) {
    internal WorkItem<TNext, TState> With<TNext, TState>(TNext data, Option<TState> checkpoint)
        => new(Id, Partition, Status, data, checkpoint, Owner, HeartbeatAt, Attempts, MaxAttempts, Priority, VisibleAt, UpdatedAt, Detail);
}

public sealed record WorkFilter(Option<Guid> Id = default, Seq<WorkStatus> Status = default, Option<NodaTime.Duration> StaleAfter = default, Option<Guid> After = default,
    Option<int> Limit = default, Option<Instant> UpdatedSince = default, Option<string> Partition = default);

public sealed record Dedupe(string Key, Option<NodaTime.Duration> For = default);

public sealed record WorkOutcome(
    WorkStatus Status,
    [property: Description("Time until the work is due again. A negative one keeps it ahead of work of its priority that came later")] NodaTime.Duration Delay = default,
    Option<string> Detail = default) {
    public static WorkOutcome Complete { get; } = new(WorkStatus.Completed);

    public static WorkOutcome Cancel { get; } = new(WorkStatus.Cancelled);

    public static WorkOutcome Retry(NodaTime.Duration delay = default, Option<string> detail = default) => new(WorkStatus.Ready, delay, detail);

    public static WorkOutcome DeadLetter(string detail) => new(WorkStatus.DeadLettered, Detail: detail);
}

public sealed record LeaseUpdate(Option<EncodedBytes> Checkpoint = default, Option<NodaTime.Duration> Extension = default, Option<WorkOutcome> Outcome = default) {
    internal bool IsValid
        => (Extension.IsNone || Outcome.IsNone)
            && Extension.ForAll(static span => span > NodaTime.Duration.Zero)
            && Outcome.ForAll(static outcome => Enum.IsDefined(outcome.Status) && outcome.Status is not WorkStatus.Leased);
}

public sealed record LeaseTransition(LeaseOutcome Outcome, Option<Instant> ExpiresAt);

public sealed record Lease<TData, TCheckpoint>(string Queue, Guid Id, string Partition, DeliveryToken Token, TData Data, Option<TCheckpoint> Resume, int Attempt,
    Instant ExpiresAt) {
    internal Option<StoreCodec<TCheckpoint>> Codec { get; init; }

    public Operation<LeaseTransition> Renew(NodaTime.Duration extension) => Work.Apply(Queue, Id, Token, new LeaseUpdate(Extension: extension));

    public Operation<LeaseTransition> Checkpoint(TCheckpoint state, Option<NodaTime.Duration> extension = default)
        => Work.Apply(Queue, Id, Token, Codec
            .ToFin(Fault.Of(StorageReason.Invalid, (Queue, Id, Checkpoint: typeof(TCheckpoint))))
            .Bind(codec => codec.Encode(state))
            .Map(bytes => new LeaseUpdate(bytes, extension)));

    public Operation<LeaseTransition> Finish(WorkOutcome outcome) => Work.Apply(Queue, Id, Token, new LeaseUpdate(Outcome: outcome));
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record ReleaseAction {
    public sealed record Cancel : ReleaseAction;

    public sealed record Requeue(Option<NodaTime.Duration> Delay) : ReleaseAction;

    public sealed record Reclaim(Option<NodaTime.Duration> StaleAfter) : ReleaseAction;

    public sealed record Prioritize(int Priority) : ReleaseAction;
}

public sealed record WorkerOptions(NodaTime.Duration LeaseDuration, NodaTime.Duration HeartbeatInterval, TimeProvider Clock) {
    public NodaTime.Duration InitialBackoff { get; init; } = NodaTime.Duration.FromMilliseconds(250);

    public NodaTime.Duration MaxBackoff { get; init; } = NodaTime.Duration.FromSeconds(5);

    public NodaTime.Duration BusyRetryDelay { get; init; } = NodaTime.Duration.FromMilliseconds(50);

    public NodaTime.Duration MaxBusyRetryDelay { get; init; } = NodaTime.Duration.FromSeconds(1);

    public int MaxBusyRetries { get; init; } = 8;

    public Option<int> MaxActive { get; init; }

    [Description("Ends once no work waits and no worker holds any, so work a dead worker held is done first")]
    public bool StopWhenIdle { get; init; }

    public Option<int> MaxLeases { get; init; }

    public Func<Error, WorkOutcome> OnFailure { get; init; } = static error => WorkOutcome.Retry(detail: Some(error.Message));

    public Func<WorkOutcome> OnShutdown { get; init; } = static () => WorkOutcome.Retry(detail: Some("worker stopping"));

    public Option<Func<CancellationToken, ValueTask>> WaitForSignal { get; init; }

    internal Fin<Unit> Validated()
        => Fault.Unless(
            LeaseDuration > NodaTime.Duration.Zero
                && HeartbeatInterval > NodaTime.Duration.Zero
                && HeartbeatInterval < LeaseDuration
                && InitialBackoff > NodaTime.Duration.Zero
                && MaxBackoff >= InitialBackoff
                && BusyRetryDelay > NodaTime.Duration.Zero
                && MaxBusyRetryDelay > NodaTime.Duration.Zero
                && MaxBusyRetries >= 0
                && MaxActive.ForAll(static limit => limit >= 1)
                && MaxLeases.ForAll(static limit => limit >= 1),
            StorageReason.Invalid,
            this);
}

public sealed record LeaseRunOutcome(Guid Id, DeliveryToken Token, LeaseOutcome Lease, Option<WorkOutcome> Outcome = default, Option<Error> Cause = default);

public sealed class LeaseScope<TData, TCheckpoint> {
    private readonly Store _store;
    private readonly WorkerOptions _options;
    private readonly CancellationTokenSource _work;
    private readonly Atom<(Instant ExpiresAt, long Renewed)> _held;
    private readonly Atom<Option<(LeaseOutcome Outcome, Option<Error> Cause)>> _loss = Atom(Option<(LeaseOutcome Outcome, Option<Error> Cause)>.None);

    internal LeaseScope(Store store, Lease<TData, TCheckpoint> lease, WorkerOptions options, CancellationTokenSource work)
        => (_store, Lease, _options, _work, Token, _held) = (store, lease, options, work, work.Token, Atom((lease.ExpiresAt, Renewed: options.Clock.GetTimestamp())));

    public Lease<TData, TCheckpoint> Lease { get; }

    public CancellationToken Token { get; }

    public Instant ExpiresAt => _held.Value.ExpiresAt;

    internal Option<(LeaseOutcome Outcome, Option<Error> Cause)> Loss => _loss.Value;

    public IO<LeaseTransition> Renew() => Applied(Lease.Renew(_options.LeaseDuration), identity);

    public IO<LeaseTransition> Checkpoint(TCheckpoint state, bool renew = true) => Applied(Lease.Checkpoint(state, Extension(renew)), identity);

    [Description("Commits what the work writes together with its checkpoint, and runs none of it once the lease is gone")]
    public IO<TResult> Checkpoint<TResult>(Func<Store, IO<(TCheckpoint State, TResult Result)>> work, bool renew = true)
        => Applied(Operation.Transaction(scoped => scoped.Run(Work.Apply(Lease.Queue, Lease.Id, Lease.Token, new LeaseUpdate())).Bind(held => held.Outcome is LeaseOutcome.Applied
                ? (from done in work(scoped)
                   from saved in scoped.Run(Lease.Checkpoint(done.State, Extension(renew)))
                   select (Transition: saved, Result: Some(done.Result)))
                : IO.pure((Transition: held, Result: Option<TResult>.None)))),
            static done => done.Transition).Bind(static done => IO.lift(done.Result.ToFin(Errors.Cancelled)));

    private Option<NodaTime.Duration> Extension(bool renew) => renew ? Some(_options.LeaseDuration) : None;

    private IO<T> Applied<T>(Operation<T> operation, Func<T, LeaseTransition> transition)
        => from begun in IO.lift(_options.Clock.GetTimestamp)
           from result in Work.Retried(_store, operation, _options, done => transition(done).Outcome)
           from held in Observed(transition(result), begun) switch {
               LeaseOutcome.Applied => IO.pure(result),
               LeaseOutcome.Cancelled => IO.fail<T>(Errors.Cancelled),
               LeaseOutcome.Busy => IO.fail<T>(Fault.Of(StorageReason.Contended, (Lease.Queue, Lease.Id))),
               LeaseOutcome.Lost => IO.fail<T>(Fault.Of(StorageReason.Fenced, (Lease.Queue, Lease.Id))),
           }
           select held;

    internal LeaseOutcome Observed(Fin<LeaseTransition> answer, long begun) {
        (LeaseOutcome outcome, Option<Instant> expiry, Option<Error> cause) = answer.Match(
            Succ: static transition => (transition.Outcome, transition.ExpiresAt, Option<Error>.None),
            Fail: static error => (LeaseOutcome.Busy, Option<Instant>.None, Some(error)));
        _ = expiry.Iter(next => _held.Swap(held => next > held.ExpiresAt ? (next, begun) : held));
        bool lasts = _options.Clock.GetElapsedTime(_held.Value.Renewed) + _options.HeartbeatInterval.ToTimeSpan() < _options.LeaseDuration.ToTimeSpan();
        LeaseOutcome settled = outcome is LeaseOutcome.Busy && !lasts ? LeaseOutcome.Lost : outcome;
        if (settled is LeaseOutcome.Cancelled or LeaseOutcome.Lost) {
            _ = _loss.Swap(prior => prior || Some((Outcome: settled, Cause: cause)));
            try {
                _work.Cancel();
            } catch (ObjectDisposedException) { }
        }

        return settled;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Work {

    // --- [QUEUES]

    public static Operation<WriteOutcome<Guid>> Enqueue<TData>(string queue, string partition, TData data, StoreCodec<TData> codec, int maxAttempts, int priority = 0,
        Option<NodaTime.Duration> delay = default, Option<Dedupe> dedupe = default)
        => Enqueue(queue, partition, codec.Encode(data), maxAttempts, priority, delay, dedupe);

    internal static Operation<WriteOutcome<Guid>> Enqueue(string queue, string partition, Fin<EncodedBytes> data, int maxAttempts, int priority,
        Option<NodaTime.Duration> delay, Option<Dedupe> dedupe)
        => (
                Fault.Unless(
                    maxAttempts >= 1
                        && delay.ForAll(static span => span >= NodaTime.Duration.Zero)
                        && dedupe.ForAll(static held => !string.IsNullOrEmpty(held.Key) && held.For.ForAll(static span => span >= NodaTime.Duration.Zero)),
                    StorageReason.Invalid,
                    (Queue: queue, MaxAttempts: maxAttempts, Delay: delay, Dedupe: dedupe)),
                data)
            .Apply(static (_, encoded) => encoded)
            .As()
            .Writing(dedupe.IsSome ? Replay.Idempotent : Replay.Atomic, (target, encoded) => target.Enqueue(queue, partition, encoded, priority, maxAttempts, delay, dedupe));

    public static Operation<Seq<Lease<TData, TCheckpoint>>> Lease<TData, TCheckpoint>(string queue, WorkerId worker, NodaTime.Duration lease, StoreCodec<TData> dataCodec,
        StoreCodec<TCheckpoint> checkpointCodec, int count = 1, Option<string> partition = default, Option<int> maxActive = default) {
        return Lease(queue, worker, lease, count, partition, maxActive, found => found.Traverse(Decode).As());

        Fin<Lease<TData, TCheckpoint>> Decode(Lease<EncodedBytes, EncodedBytes> held)
            => (dataCodec.Decode(held.Data), held.Resume.Traverse(checkpointCodec.Decode).As())
                .Apply((data, resume) => new Lease<TData, TCheckpoint>(held.Queue, held.Id, held.Partition, held.Token, data, resume, held.Attempt, held.ExpiresAt) {
                    Codec = Some(checkpointCodec),
                })
                .As();
    }

    internal static Operation<TResult> Lease<TResult>(string queue, WorkerId worker, NodaTime.Duration lease, int count, Option<string> partition, Option<int> maxActive,
        Func<Seq<Lease<EncodedBytes, EncodedBytes>>, Fin<TResult>> read) {
        Operation<TResult> claim = Fault
            .Unless(
                count >= 1 && lease > NodaTime.Duration.Zero && maxActive.ForAll(static limit => limit >= 1),
                StorageReason.Invalid,
                (Queue: queue, Count: count, Lease: lease, MaxActive: maxActive))
            .Writing(Replay.Atomic, (target, _) => target.Lease(queue, worker, lease, count, partition, maxActive).Then(found => IO.lift(read(found))));
        Scope.WriteTransaction write = new();
        Operation<TResult> scoped = claim.In(write);
        return new(Replay.Atomic, (target, scope, policy) =>
            (scope.IsNone && target.Capabilities.HasFlag(StoreCapabilities.WriteTransaction) ? scoped : claim).Prepare()(target, scope, policy));
    }

    internal static Operation<LeaseTransition> Apply(string queue, Guid id, DeliveryToken token, Fin<LeaseUpdate> update)
        => update.Bind(held => Fault.Unless(held.IsValid, StorageReason.Invalid, (Queue: queue, Id: id, Update: held)).Map(_ => held))
            .Writing(update.Exists(static held => held is { Extension.IsNone: true, Outcome.IsNone: true }) ? Replay.Idempotent : Replay.Atomic,
                (target, held) => target.ApplyLease(queue, id, token, held));

    public static Operation<bool> Release(string queue, Guid id, ReleaseAction action)
        => Fault
            .Unless(
                action switch {
                    ReleaseAction.Cancel or ReleaseAction.Prioritize => true,
                    ReleaseAction.Requeue { Delay: var delay } => delay.ForAll(static span => span >= NodaTime.Duration.Zero),
                    ReleaseAction.Reclaim { StaleAfter: var staleAfter } => staleAfter.ForAll(static span => span >= NodaTime.Duration.Zero),
                },
                StorageReason.Invalid,
                (Queue: queue, Id: id, Action: action))
            .Writing(Replay.Atomic, (target, _) => target.Release(queue, id, action));

    public static Operation<Seq<WorkItem<Unit, Unit>>> Inspect(string queue, Option<WorkFilter> where = default)
        => ValidFilter(queue, where).Reading((target, valid) => target.InspectSummary(queue, valid));

    public static Operation<Seq<WorkItem<TData, TCheckpoint>>> Inspect<TData, TCheckpoint>(string queue, StoreCodec<TData> dataCodec, StoreCodec<TCheckpoint> checkpointCodec,
        Option<WorkFilter> where = default)
        => Inspect(queue, where, items => items.Traverse(item => (dataCodec.Decode(item.Data), item.Checkpoint.Traverse(checkpointCodec.Decode).As())
            .Apply(item.With)
            .As()).As());

    internal static Operation<TResult> Inspect<TResult>(string queue, Option<WorkFilter> where, Func<Seq<WorkItem<EncodedBytes, EncodedBytes>>, Fin<TResult>> read)
        => ValidFilter(queue, where).Reading((target, valid) => target.Inspect(queue, valid).Then(items => IO.lift(read(items))));

    private static Fin<WorkFilter> ValidFilter(string queue, Option<WorkFilter> where) {
        WorkFilter filter = where.IfNone(static () => new WorkFilter());
        return Fault
            .Unless(
                filter.Limit.ForAll(static limit => limit >= 1) && filter.StaleAfter.ForAll(static span => span >= NodaTime.Duration.Zero) && filter.Status.ForAll(Enum.IsDefined),
                StorageReason.Invalid,
                (Queue: queue, Where: filter))
            .Map(_ => filter);
    }

    // --- [WORKERS]

    public static IO<LeaseRunOutcome> ExecuteLease<TData, TCheckpoint>(Store store, Lease<TData, TCheckpoint> lease, WorkerOptions options,
        Func<LeaseScope<TData, TCheckpoint>, IO<WorkOutcome>> execute)
        => IO.lift(options.Validated()).Bind(_ => IO.liftVAsync(env => ExecuteLeaseAsync(store, lease, options, execute, env)));

    public static IO<long> RunWorker<TData, TCheckpoint>(
        Store store,
        string queue,
        WorkerId worker,
        StoreCodec<TData> dataCodec,
        StoreCodec<TCheckpoint> checkpointCodec,
        WorkerOptions options,
        Func<LeaseScope<TData, TCheckpoint>, IO<WorkOutcome>> execute,
        Option<string> partition = default,
        Func<LeaseRunOutcome, IO<Unit>>? onOutcome = null) {
        return RunWorkerCore(store, Lease(queue, worker, options.LeaseDuration, dataCodec, checkpointCodec, partition: partition, maxActive: options.MaxActive)
                .Map(static leases => leases.Head),
            Inspect(queue, new WorkFilter(Status: [WorkStatus.Ready, WorkStatus.Leased], Limit: 1, Partition: partition)).Map(static open => !open.IsEmpty),
            options, ProcessAsync);

        async ValueTask<Unit> ProcessAsync(Lease<TData, TCheckpoint> lease, EnvIO env) {
            LeaseRunOutcome outcome = await ExecuteLeaseAsync(store, lease, options, execute, env).ConfigureAwait(false);
            using EnvIO reportEnv = EnvIO.New(env.Resources, CancellationToken.None, syncContext: env.SyncContext);
            return onOutcome is { } callback ? await callback(outcome).RunAsync(reportEnv).ConfigureAwait(false) : unit;
        }
    }

    public static IO<long> RunWorker<TData, TCheckpoint>(Store store, Operation<Option<Lease<TData, TCheckpoint>>> claim,
        Operation<bool> pending, WorkerOptions options, Func<Lease<TData, TCheckpoint>, IO<Unit>> process)
        => RunWorkerCore(store, claim, pending, options, (lease, env) => process(lease).RunAsync(env));

    private static IO<long> RunWorkerCore<TData, TCheckpoint>(Store store, Operation<Option<Lease<TData, TCheckpoint>>> claim,
        Operation<bool> pending, WorkerOptions options, Func<Lease<TData, TCheckpoint>, EnvIO, ValueTask<Unit>> process) {
        IO<Option<Option<Lease<TData, TCheckpoint>>>> attempt = store.Run(claim).Map(Some);
        IO<Option<Option<Lease<TData, TCheckpoint>>>> take = claim.Replay is Replay.Once ? attempt : attempt
            | @catch(static error => StorageFailure.Aborted(error) && StorageReason.Contended.IsCauseOf(error),
                static _ => IO.pure(Option<Option<Lease<TData, TCheckpoint>>>.None));
        return IO.lift(options.Validated()).Bind(_ => IO.liftVAsync(RunLoopAsync));

        async ValueTask<long> RunLoopAsync(EnvIO env) {
            long processed = 0L;
            NodaTime.Duration backoff = options.InitialBackoff;
            try {
                while (!env.Token.IsCancellationRequested && !options.MaxLeases.Exists(limit => processed >= limit)) {
                    Option<Option<Lease<TData, TCheckpoint>>> claimed = await take.RunAsync(env).ConfigureAwait(false);
                    if (claimed.Flatten().ValueUnsafe() is { } lease) {
                        _ = await process(lease, env).ConfigureAwait(false);
                        processed++;
                        backoff = options.InitialBackoff;
                    } else if (claimed.IsSome && options.StopWhenIdle && !await store.Run(pending).RunAsync(env).ConfigureAwait(false)) {
                        break;
                    } else {
                        backoff = await WaitIdleAsync(backoff, env.Token).ConfigureAwait(false);
                    }
                }
            } catch (OperationCanceledException) when (env.Token.IsCancellationRequested) {
            } catch (ErrorException error) when (env.Token.IsCancellationRequested && StorageReason.IsCancelled(error.ToError())) {
            }

            return processed;
        }

        async ValueTask<NodaTime.Duration> WaitIdleAsync(NodaTime.Duration current, CancellationToken token) {
            NodaTime.Duration next = NodaTime.Duration.Min(options.MaxBackoff, current + current);
            if (options.WaitForSignal.ValueUnsafe() is not { } waitSignal) {
                await Task.Delay(current.ToTimeSpan(), options.Clock, token).ConfigureAwait(false);
                return next;
            }

            using CancellationTokenSource wait = CancellationTokenSource.CreateLinkedTokenSource(token);
            Task delay = Task.Delay(current.ToTimeSpan(), options.Clock, wait.Token);
            Task signal;
            Task winner;
            try {
                signal = waitSignal(wait.Token).AsTask();
                winner = await Task.WhenAny(delay, signal).ConfigureAwait(false);
            } finally {
                await wait.CancelAsync().ConfigureAwait(false);
            }

            try {
                await Task.WhenAll(delay, signal).ConfigureAwait(false);
            } catch (OperationCanceledException) when (!token.IsCancellationRequested) {
            }

            token.ThrowIfCancellationRequested();
            return ReferenceEquals(winner, signal) ? options.InitialBackoff : next;
        }
    }

    private static async ValueTask<LeaseRunOutcome> ExecuteLeaseAsync<TData, TCheckpoint>(Store store, Lease<TData, TCheckpoint> lease, WorkerOptions options,
        Func<LeaseScope<TData, TCheckpoint>, IO<WorkOutcome>> execute, EnvIO env) {
        if (env.Token.IsCancellationRequested)
            return await SettledAsync(options.OnShutdown(), interrupted: true).ConfigureAwait(false);

        using CancellationTokenSource work = CancellationTokenSource.CreateLinkedTokenSource(env.Token);
        using CancellationTokenSource beats = CancellationTokenSource.CreateLinkedTokenSource(env.Token);
        LeaseScope<TData, TCheckpoint> scope = new(store, lease, options, work);
        Task beating = BeatAsync();
        Fin<WorkOutcome> done;
        try {
            using EnvIO workEnv = EnvIO.New(resources: null, token: work.Token, source: work, syncContext: env.SyncContext);
            done = await IO.lift(() => execute(scope)).Flatten().Bracket().Try().runFin.As().RunAsync(workEnv).ConfigureAwait(false);
        } catch (OperationCanceledException) when (work.IsCancellationRequested) {
            done = Errors.Cancelled;
        } finally {
            await beats.CancelAsync().ConfigureAwait(false);
            await beating.ConfigureAwait(false);
        }

        return await scope.Loss.Match(
            Some: loss => loss.Outcome is LeaseOutcome.Cancelled
                ? SettledAsync(WorkOutcome.Cancel, interrupted: true)
                : ValueTask.FromResult(new LeaseRunOutcome(lease.Id, lease.Token, LeaseOutcome.Lost, Cause: loss.Cause)),
            None: () => env.Token.IsCancellationRequested
                ? SettledAsync(options.OnShutdown(), interrupted: true)
                : SettledAsync(done.IfFail(error => StorageReason.IsCancelled(error) ? WorkOutcome.Cancel : options.OnFailure(error)), interrupted: false)).ConfigureAwait(false);

        async Task BeatAsync() {
            using EnvIO beatEnv = EnvIO.New(resources: null, token: beats.Token, source: beats, syncContext: null);
            IO<Fin<LeaseTransition>> beat = Retried(store, lease.Renew(options.LeaseDuration), options, static transition => transition.Outcome).Try().runFin.As();
            try {
                while (scope.Loss.IsNone) {
                    await Task.Delay(options.HeartbeatInterval.ToTimeSpan(), options.Clock, beats.Token).ConfigureAwait(false);
                    long begun = options.Clock.GetTimestamp();
                    Fin<LeaseTransition> answer = await beat.RunAsync(beatEnv).ConfigureAwait(false);
                    beats.Token.ThrowIfCancellationRequested();
                    _ = scope.Observed(answer, begun);
                }
            } catch (OperationCanceledException) when (beats.Token.IsCancellationRequested) { }
        }

        async ValueTask<LeaseRunOutcome> SettledAsync(WorkOutcome outcome, bool interrupted) {
            using EnvIO finalEnv = EnvIO.New(env.Resources, CancellationToken.None, syncContext: env.SyncContext);
            Fin<LeaseTransition> settled = await Retried(store, lease.Finish(outcome), options, static transition => transition.Outcome)
                .Try().runFin.As().RunAsync(finalEnv).ConfigureAwait(false);
            return settled.Match(
                Succ: transition => new LeaseRunOutcome(lease.Id, lease.Token, transition.Outcome is LeaseOutcome.Busy ? LeaseOutcome.Lost : transition.Outcome, outcome),
                Fail: error => interrupted || StorageReason.Fenced.IsCauseOf(error)
                    ? new LeaseRunOutcome(lease.Id, lease.Token, LeaseOutcome.Lost, outcome, error)
                    : error.Throw<LeaseRunOutcome>());
        }
    }

    internal static IO<T> Retried<T>(Store store, Operation<T> operation, WorkerOptions options, Func<T, LeaseOutcome> outcome) {
        IO<Next<(int Attempt, NodaTime.Duration Delay), T>> Backoff((int Attempt, NodaTime.Duration Delay) state)
            => IO.liftAsync(env => Task.Delay(state.Delay.ToTimeSpan(), options.Clock, env.Token).ToUnit())
                .Map(_ => Next.Loop<(int Attempt, NodaTime.Duration Delay), T>(
                    (state.Attempt + 1, NodaTime.Duration.Min(options.MaxBusyRetryDelay, state.Delay + state.Delay))));

        IO<T> run = store.Run(operation);
        return operation.Replay is Replay.Once ? run : Monad.recur<IO, (int Attempt, NodaTime.Duration Delay), T>(
                (0, options.BusyRetryDelay),
                state => run.Bind(result => outcome(result) is LeaseOutcome.Busy && state.Attempt < options.MaxBusyRetries
                    ? Backoff(state)
                    : IO.pure(Next.Done<(int Attempt, NodaTime.Duration Delay), T>(result)))
                    | @catch(error => state.Attempt < options.MaxBusyRetries && StorageFailure.Aborted(error) && StorageReason.Contended.IsCauseOf(error),
                        _ => Backoff(state)))
            .As();
    }
}
