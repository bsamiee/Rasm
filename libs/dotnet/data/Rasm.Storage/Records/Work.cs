using System.ComponentModel;
using System.Diagnostics;
using LanguageExt.Traits.Domain;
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

[ValueObject<Guid>]
[ValidationError<Fault<StorageReason>>]
[TypeShape(Marshaler = typeof(NullableKeyMarshaler<WorkId, Guid, Fault<StorageReason>>))]
public sealed partial class WorkId : DomainType<WorkId, Guid> {
    public static Fin<WorkId> From(Guid value) => TryCreate(value, out WorkId? item, out Fault<StorageReason>? fault) ? item : fault;

    public Guid To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<StorageReason>? validationError, ref Guid value)
        => validationError = value == Guid.Empty ? Fault.Of(StorageReason.Invalid, (Type: typeof(WorkId), Value: value)) : null;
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

public sealed record WorkItem<TData, TCheckpoint>(WorkId Id, string Partition, WorkStatus Status, TData Data, Option<TCheckpoint> Checkpoint, Option<WorkerId> Owner,
    Option<Instant> HeartbeatAt, int Attempts, int MaxAttempts, int Priority, Instant VisibleAt, Instant UpdatedAt, Option<string> Detail);

public sealed record WorkSummary(WorkId Id, string Partition, WorkStatus Status, bool HasCheckpoint, Option<WorkerId> Owner, Option<Instant> HeartbeatAt, int Attempts,
    int MaxAttempts, int Priority, Instant VisibleAt, Instant UpdatedAt, Option<string> Detail);

public sealed record WorkFilter(Option<WorkId> Id = default, Option<WorkStatus> Status = default, Option<NodaTime.Duration> StaleAfter = default, Option<WorkId> After = default,
    Option<int> Limit = default, Option<Instant> UpdatedSince = default, Option<string> Partition = default, Seq<WorkStatus> Statuses = default);

public sealed record Dedupe(string Key, Option<NodaTime.Duration> For = default);

public sealed record LeaseTransition(LeaseOutcome Outcome, Option<Instant> ExpiresAt);

public sealed record Lease<TData, TCheckpoint>(string Queue, WorkId Id, string Partition, DeliveryToken Token, TData Data, Option<TCheckpoint> Resume, int Attempt,
    Instant ExpiresAt) {
    internal Option<StoreCodec<TCheckpoint>> Codec { get; init; }

    public Operation<LeaseOutcome> Renew(NodaTime.Duration extension)
        => Work.Update(Queue, Id, Token, new LeaseAction.Renew(extension));

    public Operation<LeaseTransition> Extend(NodaTime.Duration extension)
        => Work.Apply(Queue, Id, Token, new LeaseAction.Renew(extension));

    public Operation<LeaseOutcome> Checkpoint(TCheckpoint state)
        => Work.Update(Queue, Id, Token, EncodedCheckpoint(state, None));

    public Operation<LeaseTransition> Checkpoint(TCheckpoint state, Option<NodaTime.Duration> extension)
        => Work.Apply(Queue, Id, Token, EncodedCheckpoint(state, extension));

    public Operation<LeaseOutcome> Finish(WorkOutcome outcome)
        => Work.Update(Queue, Id, Token, new LeaseAction.Finish(outcome));

    private Fin<LeaseAction> EncodedCheckpoint(TCheckpoint state, Option<NodaTime.Duration> extension)
        => Codec
            .ToFin(Fault.Of(StorageReason.Invalid, (Queue, Id, Checkpoint: typeof(TCheckpoint))))
            .Bind(codec => codec.Encode(state))
            .Map<LeaseAction>(bytes => new LeaseAction.Checkpoint(bytes, extension));
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record WorkOutcome {
    public sealed record Complete : WorkOutcome;

    public sealed record Retry(
        [property: Description("Time until the work is due again. A negative one keeps it ahead of work of its priority that came later")] NodaTime.Duration Delay,
        Option<string> Detail = default) : WorkOutcome;

    public sealed record DeadLetter(string Detail) : WorkOutcome;

    public sealed record Cancel : WorkOutcome;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record LeaseAction {
    public sealed record Renew(NodaTime.Duration Extension) : LeaseAction;

    public sealed record Checkpoint(EncodedBytes State, Option<NodaTime.Duration> Extension = default) : LeaseAction;

    public sealed record Finish(WorkOutcome Outcome) : LeaseAction;

    internal bool IsValid
        => this switch {
            Renew { Extension: var extension } => extension > NodaTime.Duration.Zero,
            Checkpoint { Extension: var extension } => extension.ForAll(static span => span > NodaTime.Duration.Zero),
            Finish => true,
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record ReleaseAction {
    public sealed record Cancel : ReleaseAction;

    public sealed record Requeue(Option<NodaTime.Duration> Delay) : ReleaseAction;

    public sealed record Reclaim(Option<NodaTime.Duration> StaleAfter) : ReleaseAction;

    public sealed record Prioritize(int Priority) : ReleaseAction;
}

public sealed record LeaseRunnerOptions(NodaTime.Duration LeaseDuration, NodaTime.Duration HeartbeatInterval, TimeProvider Clock) {
    public NodaTime.Duration InitialBackoff { get; init; } = NodaTime.Duration.FromMilliseconds(250);

    public NodaTime.Duration MaxBackoff { get; init; } = NodaTime.Duration.FromSeconds(5);

    public NodaTime.Duration BusyRetryDelay { get; init; } = NodaTime.Duration.FromMilliseconds(50);

    public NodaTime.Duration MaxBusyRetryDelay { get; init; } = NodaTime.Duration.FromSeconds(1);

    public int MaxBusyRetries { get; init; } = 8;

    public Option<int> MaxActive { get; init; }

    public bool StopWhenIdle { get; init; }

    public Option<int> MaxLeases { get; init; }

    public Func<Error, WorkOutcome> OnFailure { get; init; } = static error => new WorkOutcome.Retry(NodaTime.Duration.Zero, Some(error.Message));

    public Func<WorkOutcome> OnShutdown { get; init; } = static () => new WorkOutcome.Retry(NodaTime.Duration.Zero, Some("worker stopping"));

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

public closed record LeaseRunOutcome(WorkId Id, DeliveryToken Token) {
    public sealed record Finished(WorkId Id, DeliveryToken Token, WorkOutcome Outcome, LeaseOutcome LeaseOutcome) : LeaseRunOutcome(Id, Token);

    public sealed record Cancelled(WorkId Id, DeliveryToken Token, LeaseOutcome LeaseOutcome) : LeaseRunOutcome(Id, Token);

    public sealed record Lost(WorkId Id, DeliveryToken Token, Option<Error> Cause = default) : LeaseRunOutcome(Id, Token);
}

public sealed class LeaseScope<TData, TCheckpoint> {
    private readonly Store _store;
    private readonly LeaseRunnerOptions _options;
    private readonly Atom<Instant> _expiresAt;
    private readonly Func<LeaseOutcome, Option<Error>, Unit> _signalLoss;

    internal LeaseScope(Store store, Lease<TData, TCheckpoint> lease, LeaseRunnerOptions options,
        Atom<Instant> expiresAt, Func<LeaseOutcome, Option<Error>, Unit> signalLoss, CancellationToken token)
        => (_store, Lease, _options, Token, _expiresAt, _signalLoss) = (store, lease, options, token, expiresAt, signalLoss);

    public Lease<TData, TCheckpoint> Lease { get; }

    public CancellationToken Token { get; }

    public Instant ExpiresAt => _expiresAt.Value;

    public IO<LeaseTransition> Checkpoint(TCheckpoint state, bool renew = true)
        => Apply(Lease.Checkpoint(state, renew ? Some(_options.LeaseDuration) : None), identity);

    public IO<(TCheckpoint Checkpoint, TDecision Decision)> Checkpoint<TDecision>(
        Func<Store, IO<(TCheckpoint Checkpoint, TDecision Decision)>> prepare, Func<Store, TDecision, IO<Unit>> settle, bool renew = true)
        => Apply(Operation.Transaction(scoped =>
                from prepared in prepare(scoped)
                from transition in scoped.Run(Lease.Checkpoint(prepared.Checkpoint, renew ? Some(_options.LeaseDuration) : None))
                from settled in transition.Outcome is LeaseOutcome.Applied ? settle(scoped, prepared.Decision) : unitIO
                select (Prepared: prepared, Transition: transition)),
            static result => result.Transition).Map(static result => result.Prepared);

    public IO<LeaseTransition> Renew() => Apply(Lease.Extend(_options.LeaseDuration), identity);

    private IO<T> Apply<T>(Operation<T> operation, Func<T, LeaseTransition> transition)
        => Work.ApplyWithBackoff(_store, operation, _options, result => transition(result).Outcome)
            .Bind(result => Observe(transition(result)) switch {
                LeaseOutcome.Applied => IO.pure(result),
                LeaseOutcome.Cancelled => IO.fail<T>(Errors.Cancelled),
                (LeaseOutcome.Lost or LeaseOutcome.Busy) and var lost => IO.fail<T>(Fault.Of(StorageReason.Fenced, (Lease.Queue, Lease.Id, lost))),
            });

    internal LeaseOutcome Observe(LeaseTransition transition) {
        _ = transition.ExpiresAt.Iter(next => _expiresAt.Swap(current => Instant.Max(current, next)));
        _ = transition.Outcome is LeaseOutcome.Applied ? unit : _signalLoss(transition.Outcome, None);
        return transition.Outcome;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Work {

    // --- [QUEUES]

    public static Operation<WriteOutcome<WorkId>> Enqueue<TData>(string queue, string partition, TData data, StoreCodec<TData> codec, int maxAttempts, int priority = 0,
        Option<NodaTime.Duration> delay = default, Option<Dedupe> dedupe = default)
        => Enqueue(queue, partition, codec.Encode(data), maxAttempts, priority, delay, dedupe);

    internal static Operation<WriteOutcome<WorkId>> Enqueue(string queue, string partition, Fin<EncodedBytes> data, int maxAttempts, int priority,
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

    internal static Operation<LeaseOutcome> Update(string queue, WorkId id, DeliveryToken token, Fin<LeaseAction> action)
        => Apply(queue, id, token, action).Map(static transition => transition.Outcome);

    internal static Operation<LeaseTransition> Apply(string queue, WorkId id, DeliveryToken token, Fin<LeaseAction> action)
        => action.Bind(held => Fault.Unless(held.IsValid, StorageReason.Invalid, (Queue: queue, Id: id, Action: held)).Map(_ => held))
            .Writing(action.Exists(static held => held is LeaseAction.Checkpoint { Extension.IsNone: true }) ? Replay.Idempotent : Replay.Atomic,
                (target, held) => target.ApplyLease(queue, id, token, held));

    public static Operation<bool> Release(string queue, WorkId id, ReleaseAction action)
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

    public static Operation<Seq<WorkSummary>> Inspect(string queue, Option<WorkFilter> where = default) {
        WorkFilter filter = where.IfNone(static () => new WorkFilter());
        return ValidFilter(queue, filter).Reading((target, valid) => target.InspectSummary(queue, valid));
    }

    public static Operation<Seq<WorkItem<TData, TCheckpoint>>> Inspect<TData, TCheckpoint>(string queue, StoreCodec<TData> dataCodec, StoreCodec<TCheckpoint> checkpointCodec,
        Option<WorkFilter> where = default) {
        return Inspect(queue, where.IfNone(static () => new WorkFilter()), items => items.Traverse(Decode).As());

        Fin<WorkItem<TData, TCheckpoint>> Decode(WorkItem<EncodedBytes, EncodedBytes> item)
            => (dataCodec.Decode(item.Data), item.Checkpoint.Traverse(checkpointCodec.Decode).As())
                .Apply((data, checkpoint) => new WorkItem<TData, TCheckpoint>(item.Id, item.Partition, item.Status, data, checkpoint, item.Owner, item.HeartbeatAt,
                    item.Attempts, item.MaxAttempts, item.Priority, item.VisibleAt, item.UpdatedAt, item.Detail))
                .As();
    }

    internal static Operation<TResult> Inspect<TResult>(string queue, WorkFilter where, Func<Seq<WorkItem<EncodedBytes, EncodedBytes>>, Fin<TResult>> read)
        => ValidFilter(queue, where).Reading((target, valid) => target.Inspect(queue, valid).Then(items => IO.lift(read(items))));

    private static Fin<WorkFilter> ValidFilter(string queue, WorkFilter where)
        => Fault
            .Unless(
                where.Limit.ForAll(static limit => limit >= 1)
                    && where.StaleAfter.ForAll(static span => span >= NodaTime.Duration.Zero)
                    && where.Status.ForAll(Enum.IsDefined)
                    && where.Statuses.ForAll(Enum.IsDefined),
                StorageReason.Invalid,
                (Queue: queue, Where: where))
            .Map(_ => where);

    // --- [WORKERS]

    public static IO<LeaseRunOutcome> ExecuteLease<TData, TCheckpoint>(
        Store store,
        Lease<TData, TCheckpoint> lease,
        LeaseRunnerOptions options,
        Func<LeaseScope<TData, TCheckpoint>, IO<WorkOutcome>> execute)
        => IO.lift(options.Validated()).Bind(_ => IO.liftVAsync(env => ExecuteLeaseAsync(store, lease, options, execute, env)));

    public static IO<long> RunWorker<TData, TCheckpoint>(
        Store store,
        string queue,
        WorkerId worker,
        StoreCodec<TData> dataCodec,
        StoreCodec<TCheckpoint> checkpointCodec,
        LeaseRunnerOptions options,
        Func<LeaseScope<TData, TCheckpoint>, IO<WorkOutcome>> execute,
        Option<string> partition = default,
        Func<LeaseRunOutcome, IO<Unit>>? onOutcome = null) {
        return RunWorkerCore(store, Lease(queue, worker, options.LeaseDuration, dataCodec, checkpointCodec, partition: partition, maxActive: options.MaxActive)
                .Map(static leases => leases.Head),
            Inspect(queue, new WorkFilter(Limit: 1, Partition: partition, Statuses: [WorkStatus.Ready])).Map(static ready => !ready.IsEmpty),
            options, ProcessAsync);

        async ValueTask<Unit> ProcessAsync(Lease<TData, TCheckpoint> lease, EnvIO env) {
            LeaseRunOutcome outcome = await ExecuteLeaseAsync(store, lease, options, execute, env).ConfigureAwait(false);
            using EnvIO reportEnv = EnvIO.New(env.Resources, CancellationToken.None, syncContext: env.SyncContext);
            return onOutcome is { } callback ? await callback(outcome).RunAsync(reportEnv).ConfigureAwait(false) : unit;
        }
    }

    public static IO<long> RunWorker<TData, TCheckpoint>(Store store, Operation<Option<Lease<TData, TCheckpoint>>> claim,
        Operation<bool> pending, LeaseRunnerOptions options, Func<Lease<TData, TCheckpoint>, IO<Unit>> process)
        => RunWorkerCore(store, claim, pending, options, (lease, env) => process(lease).RunAsync(env));

    private static IO<long> RunWorkerCore<TData, TCheckpoint>(Store store, Operation<Option<Lease<TData, TCheckpoint>>> claim,
        Operation<bool> pending, LeaseRunnerOptions options, Func<Lease<TData, TCheckpoint>, EnvIO, ValueTask<Unit>> process) {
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

    private static async ValueTask<LeaseRunOutcome> ExecuteLeaseAsync<TData, TCheckpoint>(
        Store store,
        Lease<TData, TCheckpoint> lease,
        LeaseRunnerOptions options,
        Func<LeaseScope<TData, TCheckpoint>, IO<WorkOutcome>> execute,
        EnvIO env) {
        if (env.Token.IsCancellationRequested)
            return await FinalizeAsync(options.OnShutdown(), interrupted: true).ConfigureAwait(false);

        using CancellationTokenSource jobCts = CancellationTokenSource.CreateLinkedTokenSource(env.Token);
        using CancellationTokenSource heartbeatCts = CancellationTokenSource.CreateLinkedTokenSource(env.Token);
        Atom<Instant> expiresAt = Atom(lease.ExpiresAt);
        Atom<Option<(LeaseOutcome Outcome, Option<Error> Cause)>> loss = Atom(Option<(LeaseOutcome Outcome, Option<Error> Cause)>.None);
        int disposed = 0;

        Unit SignalLoss(LeaseOutcome outcome, Option<Error> cause) {
            _ = loss.Swap(existing => existing || Some((Outcome: outcome, Cause: cause)));
            if (Volatile.Read(ref disposed) is 0) {
                try {
                    jobCts.Cancel();
                } catch (ObjectDisposedException) { }
            }

            return unit;
        }

        LeaseScope<TData, TCheckpoint> leaseScope = new(store, lease, options, expiresAt, SignalLoss, jobCts.Token);
        Task heartbeatTask = HeartbeatAsync();
        Fin<WorkOutcome> jobResult;
        try {
            using EnvIO jobEnv = EnvIO.New(resources: null, token: jobCts.Token, source: jobCts, syncContext: env.SyncContext);
            jobResult = await IO.lift(() => execute(leaseScope)).Flatten().Bracket().Try().runFin.As().RunAsync(jobEnv).ConfigureAwait(false);
        } catch (OperationCanceledException) when (jobCts.IsCancellationRequested) {
            jobResult = Errors.Cancelled;
        } finally {
            _ = Interlocked.Exchange(ref disposed, 1);
            await heartbeatCts.CancelAsync().ConfigureAwait(false);
            await heartbeatTask.ConfigureAwait(false);
        }

        return await loss.Value.Match(
            Some: held => held.Outcome switch {
                LeaseOutcome.Cancelled => FinalizeAsync(new WorkOutcome.Cancel(), interrupted: true),
                LeaseOutcome.Lost or LeaseOutcome.Busy => ValueTask.FromResult<LeaseRunOutcome>(new LeaseRunOutcome.Lost(lease.Id, lease.Token, held.Cause)),
                LeaseOutcome.Applied => FinalizeJobAsync(),
            },
            None: FinalizeJobAsync).ConfigureAwait(false);

        ValueTask<LeaseRunOutcome> FinalizeJobAsync()
            => env.Token.IsCancellationRequested
                ? FinalizeAsync(options.OnShutdown(), interrupted: true)
                : FinalizeAsync(jobResult.IfFail(error => StorageReason.IsCancelled(error) ? new WorkOutcome.Cancel() : options.OnFailure(error)), interrupted: false);

        async Task HeartbeatAsync() {
            using EnvIO heartbeatEnv = EnvIO.New(resources: null, token: heartbeatCts.Token, source: heartbeatCts, syncContext: null);
            IO<Fin<LeaseTransition>> heartbeat = IO.liftAsync(state => Task.Delay(options.HeartbeatInterval.ToTimeSpan(), options.Clock, state.Token).ToUnit())
                .Bind(_ => ApplyWithBackoff(store, lease.Extend(options.LeaseDuration), options)).Try().runFin.As();
            long renewed = options.Clock.GetTimestamp();
            try {
                while (!heartbeatCts.Token.IsCancellationRequested) {
                    long begun = options.Clock.GetTimestamp();
                    Fin<LeaseTransition> beat = await heartbeat.RunAsync(heartbeatEnv).ConfigureAwait(false);
                    renewed = beat.IsSucc ? begun : renewed;
                    if (beat.Match(Succ: leaseScope.Observe, Fail: Failed) is not LeaseOutcome.Applied)
                        return;
                }
            } catch (OperationCanceledException) when (heartbeatCts.Token.IsCancellationRequested) { }

            LeaseOutcome Failed(Error error) {
                bool lasts = options.Clock.GetElapsedTime(renewed) + options.HeartbeatInterval.ToTimeSpan() < options.LeaseDuration.ToTimeSpan();
                _ = lasts || heartbeatCts.Token.IsCancellationRequested ? unit : SignalLoss(LeaseOutcome.Lost, Some(error));
                return lasts ? LeaseOutcome.Applied : LeaseOutcome.Lost;
            }
        }

        async ValueTask<LeaseRunOutcome> FinalizeAsync(WorkOutcome outcome, bool interrupted) {
            using EnvIO finalEnv = EnvIO.New(env.Resources, CancellationToken.None, syncContext: env.SyncContext);
            Fin<LeaseTransition> finalized = await ApplyWithBackoff(store, Apply(lease.Queue, lease.Id, lease.Token, new LeaseAction.Finish(outcome)), options)
                .Try().runFin.As().RunAsync(finalEnv).ConfigureAwait(false);
            return finalized.Match(
                Succ: transition => transition.Outcome is LeaseOutcome.Lost or LeaseOutcome.Busy
                    ? new LeaseRunOutcome.Lost(lease.Id, lease.Token)
                    : interrupted || (transition.Outcome is LeaseOutcome.Cancelled && outcome is not WorkOutcome.Cancel)
                        ? new LeaseRunOutcome.Cancelled(lease.Id, lease.Token, transition.Outcome)
                        : new LeaseRunOutcome.Finished(lease.Id, lease.Token, outcome, transition.Outcome),
                Fail: error => interrupted || StorageReason.Fenced.IsCauseOf(error)
                    ? new LeaseRunOutcome.Lost(lease.Id, lease.Token, Some(error))
                    : error.Throw<LeaseRunOutcome>());
        }
    }

    private static IO<LeaseTransition> ApplyWithBackoff(Store store, Operation<LeaseTransition> operation, LeaseRunnerOptions options)
        => ApplyWithBackoff(store, operation, options, static transition => transition.Outcome);

    internal static IO<T> ApplyWithBackoff<T>(Store store, Operation<T> operation, LeaseRunnerOptions options, Func<T, LeaseOutcome> outcome) {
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
