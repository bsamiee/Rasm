using System.Diagnostics;
using LanguageExt.Traits.Domain;
using NodaTime;

namespace Rasm.Data.Records;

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

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<Guid>]
[ValidationError<Fault<DataReason>>]
[TypeShape(Marshaler = typeof(NullableKeyMarshaler<WorkId, Guid, Fault<DataReason>>))]
public sealed partial class WorkId : DomainType<WorkId, Guid> {
    public static Fin<WorkId> From(Guid value) => TryCreate(value, out WorkId? item, out Fault<DataReason>? fault) ? item : fault;

    public Guid To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref Guid value)
        => validationError = value == Guid.Empty ? Fault.Of(DataReason.Invalid, (Type: typeof(WorkId), Value: value)) : null;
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
           from _ in guard<Error>(string.Equals(Host, local, StringComparison.OrdinalIgnoreCase), () => Fault.Of(DataReason.Invalid, (Worker: this, Local: local)))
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
            .ToFin(Fault.Of(DataReason.Invalid, (Queue, Id, Checkpoint: typeof(TCheckpoint))))
            .Bind(codec => codec.Encode(state))
            .Map<LeaseAction>(bytes => new LeaseAction.Checkpoint(bytes, extension));
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record WorkOutcome {
    public sealed record Complete : WorkOutcome;

    public sealed record Retry(NodaTime.Duration Delay, Option<string> Detail = default) : WorkOutcome;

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
            Finish { Outcome: WorkOutcome.Retry { Delay: var delay } } => delay >= NodaTime.Duration.Zero,
            Finish { Outcome: WorkOutcome.Complete or WorkOutcome.DeadLetter or WorkOutcome.Cancel } => true,
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record ReleaseAction {
    public sealed record Cancel : ReleaseAction;

    public sealed record Requeue(Option<NodaTime.Duration> Delay) : ReleaseAction;

    public sealed record Reclaim(Option<NodaTime.Duration> StaleAfter) : ReleaseAction;
}

public sealed record LeaseRunnerOptions(NodaTime.Duration LeaseDuration, NodaTime.Duration HeartbeatInterval) {
    public NodaTime.Duration InitialBackoff { get; init; } = NodaTime.Duration.FromMilliseconds(250);

    public NodaTime.Duration MaxBackoff { get; init; } = NodaTime.Duration.FromSeconds(5);

    public NodaTime.Duration BusyRetryDelay { get; init; } = NodaTime.Duration.FromMilliseconds(50);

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
                && MaxBusyRetries >= 0
                && MaxActive.ForAll(static limit => limit >= 1)
                && MaxLeases.ForAll(static limit => limit >= 1),
            DataReason.Invalid,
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

    internal LeaseScope(Store store, Lease<TData, TCheckpoint> lease, LeaseRunnerOptions options, CancellationToken token,
        Atom<Instant> expiresAt, Func<LeaseOutcome, Option<Error>, Unit> signalLoss)
        => (_store, Lease, _options, Token, _expiresAt, _signalLoss) = (store, lease, options, token, expiresAt, signalLoss);

    public Lease<TData, TCheckpoint> Lease { get; }

    public CancellationToken Token { get; }

    public Instant ExpiresAt => _expiresAt.Value;

    public IO<LeaseTransition> Checkpoint(TCheckpoint state, bool renew = true)
        => Apply(Lease.Checkpoint(state, renew ? Some(_options.LeaseDuration) : None));

    public IO<LeaseTransition> Renew() => Apply(Lease.Extend(_options.LeaseDuration));

    private IO<LeaseTransition> Apply(Operation<LeaseTransition> operation)
        => Work.ApplyWithBackoff(_store, operation, _options.BusyRetryDelay, _options.MaxBusyRetries)
            .Bind(transition => {
                _ = transition.ExpiresAt.Iter(next => _expiresAt.Swap(current => Instant.Max(current, next)));
                return transition.Outcome switch {
                    LeaseOutcome.Applied => IO.pure(transition),
                    LeaseOutcome.Cancelled => FailLoss(LeaseOutcome.Cancelled, Errors.Cancelled),
                    LeaseOutcome.Lost or LeaseOutcome.Busy => FailLoss(transition.Outcome, Fault.Of(DataReason.Fenced, (Lease.Queue, Lease.Id, transition.Outcome))),
                };
            });

    private IO<LeaseTransition> FailLoss(LeaseOutcome outcome, Error error) {
        _ = _signalLoss(outcome, None);
        return IO.fail<LeaseTransition>(error);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Work {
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
                    DataReason.Invalid,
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
                DataReason.Invalid,
                (Queue: queue, Count: count, Lease: lease, MaxActive: maxActive))
            .Writing(Replay.Atomic, (target, _) => target.Lease(queue, worker, lease, count, partition, maxActive).Then(found => IO.lift(read(found))));
        Scope.WriteTransaction write = new();
        Operation<TResult> scoped = claim.In(write);
        return new(Replay.Atomic, () => {
            PreparedPlan<TResult> direct = claim.Prepare();
            PreparedPlan<TResult> transactional = scoped.Prepare();
            return new PreparedPlan<TResult>(
                Ready: direct.Ready,
                Check: (target, scope, policy) => scope.IsNone && target.Capabilities.HasFlag(StoreCapabilities.WriteTransaction)
                    ? transactional.Check(target, scope, policy)
                    : direct.Check(target, scope, policy),
                Bind: (target, scope, policy) => scope.IsNone && target.Capabilities.HasFlag(StoreCapabilities.WriteTransaction)
                    ? transactional.Bind(target, scope, policy)
                    : direct.Bind(target, scope, policy));
        });
    }

    internal static Operation<LeaseOutcome> Update(string queue, WorkId id, DeliveryToken token, Fin<LeaseAction> action)
        => action.Bind(held => Fault.Unless(held.IsValid, DataReason.Invalid, (Queue: queue, Id: id, Action: held)).Map(_ => held))
            .Writing(action.Exists(static held => held is LeaseAction.Checkpoint { Extension.IsNone: true }) ? Replay.Idempotent : Replay.Atomic,
                (target, held) => target.UpdateLease(queue, id, token, held));

    internal static Operation<LeaseTransition> Apply(string queue, WorkId id, DeliveryToken token, Fin<LeaseAction> action)
        => action.Bind(held => Fault.Unless(held.IsValid, DataReason.Invalid, (Queue: queue, Id: id, Action: held)).Map(_ => held))
            .Writing(action.Exists(static held => held is LeaseAction.Checkpoint { Extension.IsNone: true }) ? Replay.Idempotent : Replay.Atomic,
                (target, held) => target.ApplyLease(queue, id, token, held));

    public static Operation<bool> Release(string queue, WorkId id, ReleaseAction action)
        => Fault
            .Unless(
                action switch {
                    ReleaseAction.Cancel => true,
                    ReleaseAction.Requeue { Delay: var delay } => delay.ForAll(static span => span >= NodaTime.Duration.Zero),
                    ReleaseAction.Reclaim { StaleAfter: var staleAfter } => staleAfter.ForAll(static span => span >= NodaTime.Duration.Zero),
                },
                DataReason.Invalid,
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
        return IO.lift(options.Validated()).Bind(_ => IO.liftVAsync(RunLoopAsync));

        async ValueTask<long> RunLoopAsync(EnvIO env) {
            long processed = 0L;
            NodaTime.Duration backoff = options.InitialBackoff;
            while (!env.Token.IsCancellationRequested && !options.MaxLeases.Exists(limit => processed >= limit)) {
                Fin<Seq<Lease<TData, TCheckpoint>>> claimedFin;
                try {
                    claimedFin = await store
                        .Run(Lease(queue, worker, options.LeaseDuration, dataCodec, checkpointCodec, count: 1, partition: partition, maxActive: options.MaxActive))
                        .Try()
                        .runFin
                        .As()
                        .RunAsync(env)
                        .ConfigureAwait(false);
                } catch (OperationCanceledException) when (env.Token.IsCancellationRequested) {
                    return processed;
                }

                if (claimedFin is Fin<Seq<Lease<TData, TCheckpoint>>>.Fail { Error: var claimError })
                    return env.Token.IsCancellationRequested && DataReason.IsCancelled(claimError) ? processed : claimError.Throw<long>();

                if (claimedFin is Fin<Seq<Lease<TData, TCheckpoint>>>.Succ { Value.Head: var head } && head.ValueUnsafe() is { } lease) {
                    LeaseRunOutcome outcome = await ExecuteLeaseAsync(store, lease, options, execute, env).ConfigureAwait(false);
                    if (onOutcome is { } callback) {
                        using EnvIO reportEnv = EnvIO.New(env.Resources, CancellationToken.None, syncContext: env.SyncContext);
                        _ = await callback(outcome).RunAsync(reportEnv).ConfigureAwait(false);
                    }

                    processed++;
                    backoff = options.InitialBackoff;
                    continue;
                }

                if (options.StopWhenIdle) {
                    Fin<Seq<WorkSummary>> readyFin;
                    try {
                        readyFin = await store
                            .Run(Inspect(queue, new WorkFilter(Partition: partition, Statuses: [WorkStatus.Ready], Limit: 1)))
                            .Try()
                            .runFin
                            .As()
                            .RunAsync(env)
                            .ConfigureAwait(false);
                    } catch (OperationCanceledException) when (env.Token.IsCancellationRequested) {
                        return processed;
                    }

                    if (readyFin is Fin<Seq<WorkSummary>>.Fail { Error: var readyError })
                        return env.Token.IsCancellationRequested && DataReason.IsCancelled(readyError) ? processed : readyError.Throw<long>();

                    if (readyFin is Fin<Seq<WorkSummary>>.Succ { Value.IsEmpty: true })
                        return processed;
                }

                if ((await WaitIdleAsync(backoff, env.Token).ConfigureAwait(false)).ToNullable() is not { } nextBackoff)
                    return processed;
                backoff = nextBackoff;
            }

            return processed;
        }

        async ValueTask<Option<NodaTime.Duration>> WaitIdleAsync(NodaTime.Duration current, CancellationToken token) {
            using CancellationTokenSource waitCts = CancellationTokenSource.CreateLinkedTokenSource(token);
            try {
                Task delayTask = Task.Delay(current.ToTimeSpan(), waitCts.Token);
                if (options.WaitForSignal.ValueUnsafe() is not { } waitSignal) {
                    await delayTask.ConfigureAwait(false);
                    return Some(NodaTime.Duration.Min(options.MaxBackoff, current + current));
                }

                Task signalTask = waitSignal(waitCts.Token).AsTask();
                Task completed = await Task.WhenAny(delayTask, signalTask).ConfigureAwait(false);
                await waitCts.CancelAsync().ConfigureAwait(false);
                try {
                    await Task.WhenAll(delayTask, signalTask).ConfigureAwait(false);
                } catch (OperationCanceledException) when (!token.IsCancellationRequested) { }

                if (token.IsCancellationRequested)
                    return None;

                return Some(ReferenceEquals(completed, signalTask)
                    ? options.InitialBackoff
                    : NodaTime.Duration.Min(options.MaxBackoff, current + current));
            } catch (OperationCanceledException) when (token.IsCancellationRequested) {
                return None;
            }
        }
    }

    private static async ValueTask<LeaseRunOutcome> ExecuteLeaseAsync<TData, TCheckpoint>(
        Store store,
        Lease<TData, TCheckpoint> lease,
        LeaseRunnerOptions options,
        Func<LeaseScope<TData, TCheckpoint>, IO<WorkOutcome>> execute,
        EnvIO env) {
        if (env.Token.IsCancellationRequested) {
            WorkOutcome relinquish = options.OnShutdown();
            Fin<LeaseTransition> immediate = await FinalizeAsync(relinquish).ConfigureAwait(false);
            return immediate.Match<LeaseRunOutcome>(
                Succ: transition => transition.Outcome switch {
                    LeaseOutcome.Applied or LeaseOutcome.Cancelled => new LeaseRunOutcome.Cancelled(lease.Id, lease.Token, transition.Outcome),
                    LeaseOutcome.Lost or LeaseOutcome.Busy => new LeaseRunOutcome.Lost(lease.Id, lease.Token),
                },
                Fail: error => new LeaseRunOutcome.Lost(lease.Id, lease.Token, Some(error)));
        }

        using CancellationTokenSource jobCts = CancellationTokenSource.CreateLinkedTokenSource(env.Token);
        using CancellationTokenSource heartbeatCts = CancellationTokenSource.CreateLinkedTokenSource(env.Token);
        Atom<Instant> expiresAt = Atom(lease.ExpiresAt);
        Atom<Option<(LeaseOutcome Outcome, Option<Error> Cause)>> loss = Atom(Option<(LeaseOutcome Outcome, Option<Error> Cause)>.None);
        int disposed = 0;

        Unit SignalLoss(LeaseOutcome outcome, Option<Error> cause) {
            _ = loss.Swap(existing => existing || Some((outcome, cause)));
            if (Volatile.Read(ref disposed) is 0) {
                try {
                    jobCts.Cancel();
                } catch (ObjectDisposedException) { }
            }

            return unit;
        }

        LeaseScope<TData, TCheckpoint> leaseScope = new(store, lease, options, jobCts.Token, expiresAt, SignalLoss);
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

        Option<(LeaseOutcome Outcome, Option<Error> Cause)> lost = loss.Value;
        if (lost.Exists(static held => held.Outcome is LeaseOutcome.Lost or LeaseOutcome.Busy))
            return new LeaseRunOutcome.Lost(lease.Id, lease.Token, lost.Bind(static held => held.Cause));

        if (lost.Exists(static held => held.Outcome is LeaseOutcome.Cancelled)) {
            Fin<LeaseTransition> cancelled = await FinalizeAsync(new WorkOutcome.Cancel()).ConfigureAwait(false);
            return cancelled.Match<LeaseRunOutcome>(
                Succ: transition => new LeaseRunOutcome.Cancelled(lease.Id, lease.Token, transition.Outcome),
                Fail: error => new LeaseRunOutcome.Lost(lease.Id, lease.Token, Some(error)));
        }

        if (env.Token.IsCancellationRequested) {
            WorkOutcome relinquish = options.OnShutdown();
            Fin<LeaseTransition> relinquished = await FinalizeAsync(relinquish).ConfigureAwait(false);
            return relinquished.Match<LeaseRunOutcome>(
                Succ: transition => transition.Outcome switch {
                    LeaseOutcome.Applied or LeaseOutcome.Cancelled => new LeaseRunOutcome.Cancelled(lease.Id, lease.Token, transition.Outcome),
                    LeaseOutcome.Lost or LeaseOutcome.Busy => new LeaseRunOutcome.Lost(lease.Id, lease.Token),
                },
                Fail: error => new LeaseRunOutcome.Lost(lease.Id, lease.Token, Some(error)));
        }

        WorkOutcome outcome = jobResult.IfFail(error => DataReason.IsCancelled(error) ? new WorkOutcome.Cancel() : options.OnFailure(error));
        Fin<LeaseTransition> finalized = await FinalizeAsync(outcome).ConfigureAwait(false);
        return finalized.Match<LeaseRunOutcome>(
            Succ: transition => transition.Outcome switch {
                LeaseOutcome.Applied => new LeaseRunOutcome.Finished(lease.Id, lease.Token, outcome, LeaseOutcome.Applied),
                LeaseOutcome.Cancelled => outcome is WorkOutcome.Cancel
                    ? new LeaseRunOutcome.Finished(lease.Id, lease.Token, outcome, LeaseOutcome.Cancelled)
                    : new LeaseRunOutcome.Cancelled(lease.Id, lease.Token, LeaseOutcome.Cancelled),
                LeaseOutcome.Lost or LeaseOutcome.Busy => new LeaseRunOutcome.Lost(lease.Id, lease.Token),
            },
            Fail: error => DataReason.Fenced.IsCauseOf(error)
                ? new LeaseRunOutcome.Lost(lease.Id, lease.Token, Some(error))
                : error.Throw<LeaseRunOutcome>());

        async Task HeartbeatAsync() {
            using EnvIO heartbeatEnv = EnvIO.New(resources: null, token: heartbeatCts.Token, source: heartbeatCts, syncContext: null);
            while (!heartbeatCts.Token.IsCancellationRequested) {
                try {
                    await Task.Delay(options.HeartbeatInterval.ToTimeSpan(), heartbeatCts.Token).ConfigureAwait(false);
                } catch (OperationCanceledException) {
                    return;
                }

                Fin<LeaseTransition> beat;
                try {
                    beat = await ApplyWithBackoff(
                            store,
                            lease.Extend(options.LeaseDuration),
                            options.BusyRetryDelay,
                            options.MaxBusyRetries)
                        .Try()
                        .runFin
                        .As()
                        .RunAsync(heartbeatEnv)
                        .ConfigureAwait(false);
                } catch (OperationCanceledException) when (heartbeatCts.IsCancellationRequested) {
                    return;
                }

                bool keepGoing = beat.Match(
                    Succ: transition => {
                        _ = transition.ExpiresAt.Iter(next => expiresAt.Swap(current => Instant.Max(current, next)));
                        if (transition.Outcome is LeaseOutcome.Applied)
                            return true;
                        _ = SignalLoss(transition.Outcome, None);
                        return false;
                    },
                    Fail: error => {
                        if (!heartbeatCts.Token.IsCancellationRequested)
                            _ = SignalLoss(LeaseOutcome.Lost, Some(error));
                        return false;
                    });
                if (!keepGoing)
                    return;
            }
        }

        async ValueTask<Fin<LeaseTransition>> FinalizeAsync(WorkOutcome finalOutcome) {
            using EnvIO finalEnv = EnvIO.New(env.Resources, CancellationToken.None, syncContext: env.SyncContext);
            return await ApplyWithBackoff(
                    store,
                    Apply(lease.Queue, lease.Id, lease.Token, new LeaseAction.Finish(finalOutcome)),
                    options.BusyRetryDelay,
                    options.MaxBusyRetries)
                .Try()
                .runFin
                .As()
                .RunAsync(finalEnv)
                .ConfigureAwait(false);
        }
    }

    internal static IO<LeaseTransition> ApplyWithBackoff(Store store, Operation<LeaseTransition> operation, NodaTime.Duration baseDelay, int maxRetries)
        => Monad.recur<IO, (int Attempt, NodaTime.Duration Delay), LeaseTransition>(
            (0, baseDelay),
            state => store.Run(operation).Bind(transition => transition.Outcome is LeaseOutcome.Busy && state.Attempt < maxRetries
                ? IO.yieldFor(state.Delay.ToTimeSpan()).Map(_ => Next.Loop<(int Attempt, NodaTime.Duration Delay), LeaseTransition>(
                    (state.Attempt + 1, NodaTime.Duration.Min(NodaTime.Duration.FromSeconds(1), state.Delay + state.Delay))))
                : IO.pure(Next.Done<(int Attempt, NodaTime.Duration Delay), LeaseTransition>(transition)))).As();

    private static Fin<WorkFilter> ValidFilter(string queue, WorkFilter where)
        => Fault
            .Unless(
                where.Limit.ForAll(static limit => limit >= 1)
                    && where.StaleAfter.ForAll(static span => span >= NodaTime.Duration.Zero)
                    && where.Status.ForAll(Enum.IsDefined)
                    && where.Statuses.ForAll(Enum.IsDefined),
                DataReason.Invalid,
                (Queue: queue, Where: where))
            .Map(_ => where);
}
