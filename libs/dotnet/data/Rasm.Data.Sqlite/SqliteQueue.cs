using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Sqlite;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record WorkRow(WorkId Id, string Queue, string Partition, WorkStatus Status, int Priority, byte[] Data, CodecKind DataCodec, int MaxAttempts, Instant VisibleAt, string? DedupeKey,
    int Attempts = 0, long Fence = 0, Guid? Token = null, Instant? LeaseUntil = null, string? OwnerHost = null, int? OwnerPid = null, Instant? OwnerStart = null, Instant? HeartbeatAt = null,
    byte[]? Checkpoint = null, CodecKind? CheckpointCodec = null, bool CancelRequested = false, string? Detail = null) {
    internal Option<EncodedBytes> Resume => (Checkpoint, CheckpointCodec) is ( { } bytes, { } codec) ? new EncodedBytes(codec, bytes) : None;

    internal WorkRow Ended(WorkStatus status) => this with { Status = status, Token = null, LeaseUntil = null, OwnerHost = null, OwnerPid = null, OwnerStart = null };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SqliteQueue {
    internal static StoreSchema Owned(StoreSchema schema)
        => schema.Entity<WorkRow>(
            static map => map.HasTableName("_work").HasPrimaryKey(static row => row.Id),
            [
                new SchemaSpec<WorkRow>.Index(
                    "_work_dedupe",
                    IndexKind.Unique,
                    [ColumnRef.Of(static (WorkRow row) => row.Queue), ColumnRef.Of(static (WorkRow row) => row.Partition), ColumnRef.Of(static (WorkRow row) => row.DedupeKey)],
                    Filter.In(static (WorkRow row) => row.Status, [WorkStatus.Ready, WorkStatus.Leased])),
                new SchemaSpec<WorkRow>.Index(
                    "_work_ready",
                    IndexKind.BTree,
                    [
                        ColumnRef.Of(static (WorkRow row) => row.Queue),
                        ColumnRef.Of(static (WorkRow row) => row.Status),
                        ColumnRef.Of(static (WorkRow row) => row.Priority),
                        ColumnRef.Of(static (WorkRow row) => row.VisibleAt),
                        ColumnRef.Of(static (WorkRow row) => row.Id),
                    ]),
                new SchemaSpec<WorkRow>.Check("_work_status", Filter.In(static (WorkRow row) => row.Status, toSeq(Enum.GetValues<WorkStatus>()))),
            ]);

    // --- [STATEMENTS]

    internal static Fin<Func<DataConnection, Instant, IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<string> dedupeKey)
        => Fin.Succ((DataConnection db, Instant at) =>
            from live in dedupeKey
                .Traverse(key => IO
                    .liftAsync(env => db.GetTable<WorkRow>()
                        .Where(row => row.Queue == queue && row.Partition == partition && row.DedupeKey == key && (row.Status == WorkStatus.Ready || row.Status == WorkStatus.Leased))
                        .Select(static row => row.Id)
                        .FirstOrDefaultAsync(env.Token))
                    .Map(static id => Optional(id)))
                .As()
            from outcome in live
                .Flatten()
                .Map(static id => IO.pure(new WriteOutcome<WorkId>(id, Deduplicated: true)))
                .IfNone(() =>
                    from id in IO.lift(WorkId.From(Guid.CreateVersion7(at.ToDateTimeOffset())))
                    from written in IO.liftAsync(env => db.InsertAsync(
                        new WorkRow(
                            id,
                            queue,
                            partition,
                            WorkStatus.Ready,
                            priority,
                            data.Bytes.ToArray(),
                            data.Kind,
                            maxAttempts,
                            at + delay.IfNone(NodaTime.Duration.Zero),
                            dedupeKey.ValueUnsafe()),
                        token: env.Token))
                    select new WriteOutcome<WorkId>(id, Deduplicated: false))
            select outcome);

    internal static Fin<Func<DataConnection, Instant, IO<Option<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, Option<string> partition)
        => Fin.Succ((DataConnection db, Instant at) =>
            from lapsed in IO.liftAsync(env => Due(db, queue, partition, at).Where(static row => row.CancelRequested || row.Attempts >= row.MaxAttempts).ToArrayAsync(env.Token))
            from swept in toSeq(lapsed).MapM(row => Saved(db, row.Ended(row.CancelRequested ? WorkStatus.Cancelled : WorkStatus.DeadLettered) with { Fence = row.Fence + 1 }))
            from next in IO.liftAsync(env => Due(db, queue, partition, at)
                .OrderByDescending(static row => row.Priority)
                .ThenBy(static row => row.Status == WorkStatus.Ready ? row.VisibleAt : row.LeaseUntil)
                .ThenBy(static row => row.Id)
                .FirstOrDefaultAsync(env.Token))
            from token in IO.lift(() => Guid.CreateVersion7(at.ToDateTimeOffset()))
            let claimed = Optional(next).Map(row => row with {
                Status = WorkStatus.Leased,
                Attempts = row.Attempts + 1,
                Fence = row.Fence + 1,
                Token = token,
                LeaseUntil = at + lease,
                OwnerHost = worker.Host,
                OwnerPid = worker.ProcessId,
                OwnerStart = worker.ProcessStart,
                HeartbeatAt = at,
            })
            from written in claimed.Traverse(row => Saved(db, row)).As()
            select claimed.Map(row => new Lease<EncodedBytes, EncodedBytes>(
                row.Queue,
                row.Id,
                row.Partition,
                new DeliveryToken(row.Fence, token),
                new EncodedBytes(row.DataCodec, row.Data),
                row.Resume,
                row.Attempts,
                at + lease)));

    internal static Fin<Func<DataConnection, Instant, IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => Fin.Succ((DataConnection db, Instant at) =>
            from found in Found(db, queue, id)
            let update = found
                .Map<(Option<WorkRow> Next, LeaseOutcome Outcome)>(row => (row.Status, Held: row.Fence == token.Fence && row.Token == token.Token, row.CancelRequested, Live: row.LeaseUntil > at) switch {
                    (WorkStatus.Leased, true, true, _) => (row.Ended(WorkStatus.Cancelled), LeaseOutcome.Cancelled),
                    (WorkStatus.Leased, true, false, true) => (action switch {
                        LeaseAction.Renew { Extension: var extension } => row with { LeaseUntil = at + extension },
                        LeaseAction.Checkpoint { State: var state } => row with { Checkpoint = state.Bytes.ToArray(), CheckpointCodec = state.Kind },
                        LeaseAction.Finish { Outcome: WorkOutcome.Complete } => row.Ended(WorkStatus.Completed),
                        LeaseAction.Finish { Outcome: WorkOutcome.Retry { Delay: var delay, Detail: var detail } }
                            => row.Ended(row.Attempts < row.MaxAttempts ? WorkStatus.Ready : WorkStatus.DeadLettered) with { VisibleAt = at + delay, Detail = detail.ValueUnsafe() ?? row.Detail },
                        LeaseAction.Finish { Outcome: WorkOutcome.DeadLetter { Detail: var detail } } => row.Ended(WorkStatus.DeadLettered) with { Detail = detail },
                        LeaseAction.Finish { Outcome: WorkOutcome.Cancel } => row.Ended(WorkStatus.Cancelled),
                    }, LeaseOutcome.Applied),
                    (WorkStatus.Cancelled, _, _, _) => (None, LeaseOutcome.Cancelled),
                    (WorkStatus.Ready or WorkStatus.Leased or WorkStatus.Completed or WorkStatus.DeadLettered, _, _, _) => (None, LeaseOutcome.Lost),
                })
                .IfNone((None, LeaseOutcome.Lost))
            from written in update.Next.Traverse(row => Saved(db, row with { HeartbeatAt = at })).As()
            select update.Outcome);

    internal static Fin<Func<DataConnection, Instant, IO<bool>>> Release(string queue, WorkId id, ReleaseAction action)
        => Fin.Succ((DataConnection db, Instant at) =>
            from found in Found(db, queue, id)
            let next = found.Bind<WorkRow>(row => (action, row.Status) switch {
                (ReleaseAction.Cancel, WorkStatus.Ready) => row.Ended(WorkStatus.Cancelled),
                (ReleaseAction.Cancel, WorkStatus.Leased) => row with { CancelRequested = true },
                (ReleaseAction.Requeue { Delay: var delay }, WorkStatus.Completed or WorkStatus.DeadLettered or WorkStatus.Cancelled)
                    => row with { Status = WorkStatus.Ready, VisibleAt = at + delay.IfNone(NodaTime.Duration.Zero), Attempts = 0, CancelRequested = false },
                (ReleaseAction.Reclaim { StaleAfter: var staleAfter }, WorkStatus.Leased) when staleAfter.ForAll(span => row.LeaseUntil <= at || row.HeartbeatAt <= at - span)
                    => row.Ended(WorkStatus.Ready) with { VisibleAt = at, Fence = row.Fence + 1 },
                (ReleaseAction.Cancel, WorkStatus.Completed or WorkStatus.DeadLettered or WorkStatus.Cancelled)
                    or (ReleaseAction.Requeue, WorkStatus.Ready or WorkStatus.Leased)
                    or (ReleaseAction.Reclaim, WorkStatus.Ready or WorkStatus.Leased or WorkStatus.Completed or WorkStatus.DeadLettered or WorkStatus.Cancelled) => None,
            })
            from written in next.Traverse(row => Saved(db, row)).As()
            select next.IsSome);

    internal static Fin<Func<DataConnection, Instant, IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, Option<WorkId> id, Option<WorkStatus> status,
        Option<NodaTime.Duration> staleAfter)
        => Fin.Succ((DataConnection db, Instant at) => IO
            .liftAsync(env => staleAfter
                .Map(span => at - span)
                .Fold(
                    status.Fold(
                        id.Fold(db.GetTable<WorkRow>().Where(row => row.Queue == queue), static (rows, held) => rows.Where(row => row.Id == held)),
                        static (rows, held) => rows.Where(row => row.Status == held)),
                    static (rows, silent) => rows.Where(row => row.HeartbeatAt <= silent))
                .OrderBy(static row => row.Id)
                .ToArrayAsync(env.Token))
            .Map(static found => toSeq(found).Map(static row => new WorkItem<EncodedBytes, EncodedBytes>(
                row.Id,
                row.Partition,
                row.Status,
                new EncodedBytes(row.DataCodec, row.Data),
                row.Resume,
                (row.OwnerHost, row.OwnerPid, row.OwnerStart) is ( { } host, { } process, { } start) ? new WorkerId(host, process, start) : None,
                Optional(row.HeartbeatAt),
                row.Attempts,
                row.MaxAttempts))));

    // --- [ROWS]

    private static IQueryable<WorkRow> Due(DataConnection db, string queue, Option<string> partition, Instant at)
        => partition.Fold(
            db.GetTable<WorkRow>().Where(row => row.Queue == queue
                && ((row.Status == WorkStatus.Ready && row.VisibleAt <= at) || (row.Status == WorkStatus.Leased && row.LeaseUntil <= at))),
            static (rows, name) => rows.Where(row => row.Partition == name));

    private static IO<Option<WorkRow>> Found(DataConnection db, string queue, WorkId id)
        => IO.liftAsync(env => db.GetTable<WorkRow>().FirstOrDefaultAsync(row => row.Queue == queue && row.Id == id, env.Token)).Map(static row => Optional(row));

    private static IO<int> Saved(DataConnection db, WorkRow row) => IO.liftAsync(env => db.UpdateAsync(row, token: env.Token));
}
