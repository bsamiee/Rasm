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

public sealed record WorkFilter(Option<WorkId> Id = default, Option<WorkStatus> Status = default, Option<NodaTime.Duration> StaleAfter = default, Option<WorkId> After = default,
    Option<int> Limit = default, Option<Instant> UpdatedSince = default);

public sealed record Dedupe(string Key, Option<NodaTime.Duration> For = default);

public sealed record Lease<TData, TCheckpoint>(string Queue, WorkId Id, string Partition, DeliveryToken Token, TData Data, Option<TCheckpoint> Resume, int Attempt,
    Instant ExpiresAt) {
    internal Option<StoreCodec<TCheckpoint>> Codec { get; init; }

    public Operation<LeaseOutcome> Renew(NodaTime.Duration extension)
        => Updated(Fault
            .Unless(extension > NodaTime.Duration.Zero, DataReason.Invalid, (Queue, Id, Extension: extension))
            .Map<LeaseAction>(_ => new LeaseAction.Renew(extension)));

    public Operation<LeaseOutcome> Checkpoint(TCheckpoint state)
        => Updated(Codec
            .ToFin(Fault.Of(DataReason.Invalid, (Queue, Id, Checkpoint: typeof(TCheckpoint))))
            .Bind(codec => codec.Encode(state))
            .Map<LeaseAction>(static bytes => new LeaseAction.Checkpoint(bytes)));

    public Operation<LeaseOutcome> Finish(WorkOutcome outcome)
        => Updated(Fault
            .Unless(outcome is not WorkOutcome.Retry { Delay: var delay } || delay >= NodaTime.Duration.Zero, DataReason.Invalid, (Queue, Id, Outcome: outcome))
            .Map<LeaseAction>(_ => new LeaseAction.Finish(outcome)));

    private Operation<LeaseOutcome> Updated(Fin<LeaseAction> action)
        => action.Writing(action.Exists(static held => held.IsIdempotent) ? Replay.Idempotent : Replay.Atomic, (target, held) => target.UpdateLease(Queue, Id, Token, held));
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

    public sealed record Checkpoint(EncodedBytes State) : LeaseAction;

    public sealed record Finish(WorkOutcome Outcome) : LeaseAction;

    internal bool IsIdempotent => this is not Finish;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record ReleaseAction {
    public sealed record Cancel : ReleaseAction;

    public sealed record Requeue(Option<NodaTime.Duration> Delay) : ReleaseAction;

    public sealed record Reclaim(Option<NodaTime.Duration> StaleAfter) : ReleaseAction;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Work {
    public static Operation<WriteOutcome<WorkId>> Enqueue<TData>(string queue, string partition, TData data, StoreCodec<TData> codec, int maxAttempts, int priority = 0,
        Option<NodaTime.Duration> delay = default, Option<Dedupe> dedupe = default)
        => (
                Fault.Unless(
                    maxAttempts >= 1
                        && delay.ForAll(static span => span >= NodaTime.Duration.Zero)
                        && dedupe.ForAll(static held => !string.IsNullOrEmpty(held.Key) && held.For.ForAll(static span => span >= NodaTime.Duration.Zero)),
                    DataReason.Invalid,
                    (Queue: queue, MaxAttempts: maxAttempts, Delay: delay, Dedupe: dedupe)),
                codec.Encode(data))
            .Apply(static (_, encoded) => encoded)
            .As()
            .Writing(dedupe.IsSome ? Replay.Idempotent : Replay.Atomic, (target, encoded) => target.Enqueue(queue, partition, encoded, priority, maxAttempts, delay, dedupe));

    public static Operation<Seq<Lease<TData, TCheckpoint>>> Lease<TData, TCheckpoint>(string queue, WorkerId worker, NodaTime.Duration lease, StoreCodec<TData> dataCodec,
        StoreCodec<TCheckpoint> checkpointCodec, int count = 1, Option<string> partition = default) {
        Operation<Seq<Lease<TData, TCheckpoint>>> claim = Fault
            .Unless(count >= 1 && lease > NodaTime.Duration.Zero, DataReason.Invalid, (Queue: queue, Count: count, Lease: lease))
            .Writing(Replay.Atomic, (target, _) => target.Lease(queue, worker, lease, count, partition).Then(Decoded));

        return new(Replay.Atomic, (target, scope, policy) =>
            scope.IsNone && target.Capabilities.HasFlag(StoreCapabilities.WriteTransaction)
                ? claim.In(new Scope.WriteTransaction()).Plan(target, scope, policy)
                : claim.Plan(target, scope, policy));

        IO<Seq<Lease<TData, TCheckpoint>>> Decoded(Seq<Lease<EncodedBytes, EncodedBytes>> found) => IO.lift(found.Traverse(Decode).As());

        Fin<Lease<TData, TCheckpoint>> Decode(Lease<EncodedBytes, EncodedBytes> held)
            => (dataCodec.Decode(held.Data), held.Resume.Traverse(checkpointCodec.Decode).As())
                .Apply((data, resume) => new Lease<TData, TCheckpoint>(held.Queue, held.Id, held.Partition, held.Token, data, resume, held.Attempt, held.ExpiresAt) {
                    Codec = Some(checkpointCodec),
                })
                .As();
    }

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

    public static Operation<Seq<WorkItem<TData, TCheckpoint>>> Inspect<TData, TCheckpoint>(string queue, StoreCodec<TData> dataCodec, StoreCodec<TCheckpoint> checkpointCodec,
        Option<WorkFilter> where = default) {
        WorkFilter filter = where.IfNone(static () => new WorkFilter());
        return Fault
            .Unless(
                filter.Limit.ForAll(static limit => limit >= 1) && filter.StaleAfter.ForAll(static span => span >= NodaTime.Duration.Zero),
                DataReason.Invalid,
                (Queue: queue, Where: where))
            .Reading((target, _) => target.Inspect(queue, filter).Then(items => IO.lift(items.Traverse(Decode).As())));

        Fin<WorkItem<TData, TCheckpoint>> Decode(WorkItem<EncodedBytes, EncodedBytes> item)
            => (dataCodec.Decode(item.Data), item.Checkpoint.Traverse(checkpointCodec.Decode).As())
                .Apply((data, checkpoint) => new WorkItem<TData, TCheckpoint>(item.Id, item.Partition, item.Status, data, checkpoint, item.Owner, item.HeartbeatAt,
                    item.Attempts, item.MaxAttempts, item.Priority, item.VisibleAt, item.UpdatedAt, item.Detail))
                .As();
    }
}
