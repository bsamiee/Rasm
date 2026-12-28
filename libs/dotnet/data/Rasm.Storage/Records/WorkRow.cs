using NodaTime;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WorkRow(string Queue, Guid Id, string Partition, WorkStatus Status, int Priority, Instant VisibleAt, Instant UpdatedAt, CodecKind DataCodec, byte[] Data,
    int MaxAttempts, int Attempts = 0, long Fence = 0, Guid? Token = null, string? OwnerHost = null, int? OwnerProcess = null, Instant? OwnerStart = null,
    Instant? HeartbeatAt = null, CodecKind? CheckpointCodec = null, byte[]? Checkpoint = null, bool CancelRequested = false, string? Detail = null, string? DedupeKey = null,
    NodaTime.Duration? DedupeFor = null, string? HeldKey = null) {
    internal static Seq<ColumnRef<WorkRow>> Reservation { get; } = [
        ColumnRef.Of(static (WorkRow row) => row.Queue),
        ColumnRef.Of(static (WorkRow row) => row.Partition),
        ColumnRef.Of(static (WorkRow row) => row.HeldKey),
    ];

    internal Option<EncodedBytes> Resume => (Checkpoint, CheckpointCodec) is ( { } bytes, { } codec) ? new EncodedBytes(codec, bytes) : None;

    internal Option<WorkerId> Owner => (Status, OwnerHost, OwnerProcess, OwnerStart) is (WorkStatus.Leased, { } host, { } process, { } start) ? new WorkerId(host, process, start) : None;

    internal bool Holds(Instant at) => Status is WorkStatus.Ready or WorkStatus.Leased || (DedupeFor is { } duration && duration > NodaTime.Duration.Zero && at - UpdatedAt < duration);

    // --- [PROJECTIONS]

    internal WorkItem<EncodedBytes, EncodedBytes> Described()
        => new(Id, Partition, Status, new EncodedBytes(DataCodec, Data), Resume, Owner, Optional(HeartbeatAt), Attempts, MaxAttempts, Priority, VisibleAt, UpdatedAt, Optional(Detail));

    internal Lease<EncodedBytes, EncodedBytes> Held(Guid token)
        => new(Queue, Id, Partition, new DeliveryToken(Fence, token), new EncodedBytes(DataCodec, Data), Resume, Attempts, VisibleAt);

    // --- [TRANSITIONS]

    internal WorkRow Leased(WorkerId worker, Guid token, Instant at, NodaTime.Duration lease)
        => this with {
            Status = WorkStatus.Leased,
            Attempts = Attempts + 1,
            Fence = Fence + 1,
            Token = token,
            OwnerHost = worker.Host,
            OwnerProcess = worker.ProcessId,
            OwnerStart = worker.ProcessStart,
            VisibleAt = at + lease,
            HeartbeatAt = at,
            UpdatedAt = at,
        };

    internal WorkRow Reopened(Instant at) => Moved(WorkStatus.Ready, at) with { Fence = Fence + 1, VisibleAt = at };

    internal WorkRow Updated(LeaseUpdate update, Instant at) {
        WorkRow moved = Moved(update.Outcome.Map(static outcome => outcome.Status).IfNone(WorkStatus.Leased), at) with { HeartbeatAt = at };
        WorkRow saved = update.Checkpoint.Fold(moved, static (row, state) => row with { Checkpoint = state.Bytes.ToArray(), CheckpointCodec = state.Kind });
        WorkRow extended = update.Extension.Fold(saved, (row, span) => row with { VisibleAt = Instant.Max(row.VisibleAt, at + span) });
        return update.Outcome.Fold(extended, (row, outcome) => outcome.Status switch {
            WorkStatus.Ready => row with { VisibleAt = at + outcome.Delay, Detail = outcome.Detail.ValueUnsafe() },
            WorkStatus.DeadLettered => row with { Detail = outcome.Detail.ValueUnsafe() },
            WorkStatus.Completed or WorkStatus.Cancelled or WorkStatus.Leased => row,
        });
    }

    internal Option<WorkRow> Released(ReleaseAction action, Instant at)
        => action switch {
            ReleaseAction.Cancel when Status is WorkStatus.Ready => Some(this with { CancelRequested = true, Status = WorkStatus.Cancelled, UpdatedAt = at }),
            ReleaseAction.Cancel when Status is WorkStatus.Leased => Some(this with { CancelRequested = true, UpdatedAt = at }),
            ReleaseAction.Requeue { Delay: var delay } when Status is not (WorkStatus.Ready or WorkStatus.Leased) => Some(this with {
                CancelRequested = false,
                Status = WorkStatus.Ready,
                Attempts = 0,
                HeldKey = DedupeKey,
                VisibleAt = at + delay.IfNone(NodaTime.Duration.Zero),
                UpdatedAt = at,
            }),
            ReleaseAction.Reclaim { StaleAfter: var staleAfter } when Status is WorkStatus.Leased
                && staleAfter.ForAll(span => VisibleAt <= at || HeartbeatAt <= at - span) => Some(Reopened(at)),
            ReleaseAction.Prioritize { Priority: var priority } when Status is WorkStatus.Ready or WorkStatus.Leased => Some(this with { Priority = priority, UpdatedAt = at }),
            ReleaseAction.Cancel or ReleaseAction.Requeue or ReleaseAction.Reclaim or ReleaseAction.Prioritize => None,
        };

    private WorkRow Moved(WorkStatus next, Instant at)
        => this with {
            Status = CancelRequested ? WorkStatus.Cancelled : next is WorkStatus.Ready && Attempts >= MaxAttempts ? WorkStatus.DeadLettered : next,
            UpdatedAt = at,
        };
}
