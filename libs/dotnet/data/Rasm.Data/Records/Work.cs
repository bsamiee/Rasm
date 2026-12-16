using System.Diagnostics;
using LanguageExt.Traits.Domain;
using MessagePack;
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
public sealed partial class WorkId : DomainType<WorkId, Guid> {
    public static Fin<WorkId> From(Guid value) => TryCreate(value, out WorkId? item, out Fault<DataReason>? fault) ? item : fault;

    public Guid To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref Guid value)
        => validationError = value == Guid.Empty ? Fault.Of(DataReason.Invalid, (Type: typeof(WorkId), Value: value)) : null;
}

[MessagePackObject(true)]
public readonly record struct DeliveryToken(long Fence, Guid Token);

[MessagePackObject(true)]
public sealed record WorkerId(string Host, int ProcessId, Instant ProcessStart) {
    public static IO<WorkerId> Current { get; } = use(Process.GetCurrentProcess)
        .Map(static self => new WorkerId(Environment.MachineName, Environment.ProcessId, Started(self)))
        .Bracket();

    public IO<bool> IsLocalAlive()
        => from local in IO.lift(static () => Environment.MachineName)
           from _ in guard<Error>(string.Equals(Host, local, StringComparison.OrdinalIgnoreCase), () => Fault.Of(DataReason.Invalid, (Worker: this, Local: local)))
           from alive in use(() => Process.GetProcessById(ProcessId)).Map(process => Started(process) == ProcessStart).Bracket()
               | @catch(static error => error.HasException<ArgumentException>() || error.HasException<InvalidOperationException>(), static _ => IO.pure(value: false))
           select alive;

    private static Instant Started(Process process) => process.StartTime.ToUniversalTime().ToInstant();
}

[MessagePackObject(true)]
public sealed record WorkItem<TData, TCheckpoint>(WorkId Id, string Partition, WorkStatus Status, TData Data, Option<TCheckpoint> Checkpoint, Option<WorkerId> Owner,
    Option<Instant> HeartbeatAt, int Attempts, int MaxAttempts, int Priority, Instant VisibleAt, Instant UpdatedAt, Option<string> Detail);

[MessagePackObject(true)]
public sealed record WorkFilter(Option<WorkId> Id = default, Option<WorkStatus> Status = default, Option<NodaTime.Duration> StaleAfter = default, Option<WorkId> After = default,
    Option<int> Limit = default);

[MessagePackObject(true)]
public sealed record Dedupe(string Key, Option<NodaTime.Duration> For = default);

[MessagePackObject(true)]
public sealed record Lease<TData, TCheckpoint>(string Queue, WorkId Id, string Partition, DeliveryToken Token, TData Data, Option<TCheckpoint> Resume, int Attempt,
    Instant ExpiresAt) {
    internal Option<StoreCodec<TCheckpoint>> Codec { get; init; }

    public Op<LeaseOutcome> Renew(NodaTime.Duration extension) => Updated(new LeaseAction.Renew(extension));

    public Op<LeaseOutcome> Checkpoint(TCheckpoint state)
        => Updated(Codec
            .ToFin(Fault.Of(DataReason.Invalid, (Queue, Id, Checkpoint: typeof(TCheckpoint))))
            .Bind(codec => codec.Encode(state))
            .Map<LeaseAction>(static bytes => new LeaseAction.Checkpoint(bytes)));

    public Op<LeaseOutcome> Finish(WorkOutcome outcome) => Updated(new LeaseAction.Finish(outcome));

    private Op<LeaseOutcome> Updated(Fin<LeaseAction> action)
        => action.Hooked(action.Exists(static held => held.IsIdempotent), (target, held) => target.UpdateLease(Queue, Id, Token, held));
}

[MessagePackObject(true)]
[UnionTag<Complete>(0)]
[UnionTag<Retry>(1)]
[UnionTag<DeadLetter>(2)]
[UnionTag<Cancel>(3)]
public closed record WorkOutcome {
    public sealed record Complete : WorkOutcome;

    public sealed record Retry(NodaTime.Duration Delay, Option<string> Detail = default) : WorkOutcome;

    public sealed record DeadLetter(string Detail) : WorkOutcome;

    public sealed record Cancel : WorkOutcome;
}

[MessagePackObject(true)]
[UnionTag<Renew>(0)]
[UnionTag<Checkpoint>(1)]
[UnionTag<Finish>(2)]
public closed record LeaseAction {
    public sealed record Renew(NodaTime.Duration Extension) : LeaseAction;

    public sealed record Checkpoint(EncodedBytes State) : LeaseAction;

    public sealed record Finish(WorkOutcome Outcome) : LeaseAction;

    internal bool IsIdempotent => this is not Finish;
}

[MessagePackObject(true)]
[UnionTag<Cancel>(0)]
[UnionTag<Requeue>(1)]
[UnionTag<Reclaim>(2)]
public closed record ReleaseAction {
    public sealed record Cancel : ReleaseAction;

    public sealed record Requeue(Option<NodaTime.Duration> Delay) : ReleaseAction;

    public sealed record Reclaim(Option<NodaTime.Duration> StaleAfter) : ReleaseAction;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Work {
    public static Op<WriteOutcome<WorkId>> Enqueue<TData>(string queue, string partition, TData data, StoreCodec<TData> codec, int maxAttempts, int priority = 0,
        Option<NodaTime.Duration> delay = default, Option<Dedupe> dedupe = default)
        => (Fault.Unless(maxAttempts >= 1, DataReason.Invalid, (Queue: queue, MaxAttempts: maxAttempts)), codec.Encode(data))
            .Apply(static (_, encoded) => encoded)
            .As()
            .Hooked(dedupe.IsSome, (target, encoded) => target.Enqueue(queue, partition, encoded, priority, maxAttempts, delay, dedupe));

    public static Op<Seq<Lease<TData, TCheckpoint>>> Lease<TData, TCheckpoint>(string queue, WorkerId worker, NodaTime.Duration lease, StoreCodec<TData> dataCodec,
        StoreCodec<TCheckpoint> checkpointCodec, int count = 1, Option<string> partition = default)
        => Fault
            .Unless(count >= 1, DataReason.Invalid, (Queue: queue, Count: count))
            .Hooked(idempotent: false, (target, _) => target.Lease(queue, worker, lease, count, partition).Then(found => IO.lift(found
                .Traverse(held => (dataCodec.Decode(held.Data), held.Resume.Traverse(checkpointCodec.Decode).As())
                    .Apply((data, resume) => new Lease<TData, TCheckpoint>(held.Queue, held.Id, held.Partition, held.Token, data, resume, held.Attempt, held.ExpiresAt) {
                        Codec = Some(checkpointCodec),
                    })
                    .As())
                .As())));

    public static Op<bool> Release(string queue, WorkId id, ReleaseAction action) => new Planned<bool>(Idempotent: false, (target, _) => target.Release(queue, id, action));

    public static Op<Seq<WorkItem<TData, TCheckpoint>>> Inspect<TData, TCheckpoint>(string queue, StoreCodec<TData> dataCodec, StoreCodec<TCheckpoint> checkpointCodec,
        Option<WorkFilter> where = default)
        => Fault
            .Unless(where.Bind(static held => held.Limit).ForAll(static limit => limit >= 1), DataReason.Invalid, (Queue: queue, Where: where))
            .Hooked(idempotent: true, (target, _) => target.Inspect(queue, where.IfNone(static () => new WorkFilter())).Then(items => IO.lift(items
                .Traverse(item => (dataCodec.Decode(item.Data), item.Checkpoint.Traverse(checkpointCodec.Decode).As())
                    .Apply((data, checkpoint) => new WorkItem<TData, TCheckpoint>(item.Id, item.Partition, item.Status, data, checkpoint, item.Owner, item.HeartbeatAt,
                        item.Attempts, item.MaxAttempts, item.Priority, item.VisibleAt, item.UpdatedAt, item.Detail))
                    .As())
                .As())));
}
