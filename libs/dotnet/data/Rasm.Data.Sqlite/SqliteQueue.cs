using System.Linq.Expressions;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Linq;
using NodaTime;
using Rasm.Data.Records;

namespace Rasm.Data.Sqlite;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record WorkRow(WorkId Id, string Queue, string Partition, WorkStatus Status, int Priority, ReadOnlyMemory<byte> Data, CodecKind DataCodec, int MaxAttempts, Instant VisibleAt,
    string? DedupeKey, int Attempts = 0, long Fence = 0, Guid? Token = null, Instant? LeaseUntil = null, string? OwnerHost = null, int? OwnerPid = null, Instant? OwnerStart = null,
    Instant? HeartbeatAt = null, ReadOnlyMemory<byte>? Checkpoint = null, CodecKind? CheckpointCodec = null, bool CancelRequested = false, string? Detail = null) {
    internal Option<EncodedBytes> Resume => (Checkpoint, CheckpointCodec) is ( { } bytes, { } codec) ? new EncodedBytes(codec, bytes) : None;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SqliteQueue {
    private static readonly Expression<Func<WorkRow, WorkStatus>> s_cancelled = static row => row.Status == WorkStatus.Leased ? WorkStatus.Leased : WorkStatus.Cancelled;
    private static readonly Expression<Func<WorkRow, WorkStatus>> s_reopened = static row => row.CancelRequested
        ? WorkStatus.Cancelled
        : row.Attempts < row.MaxAttempts ? WorkStatus.Ready : WorkStatus.DeadLettered;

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
        => Fin.Succ(IO<WriteOutcome<WorkId>> (DataConnection db, Instant at) => dedupeKey
            .Traverse(key => IO
                .liftAsync(env => Queued(db, queue, Some(partition))
                    .Where(row => row.DedupeKey == key && (row.Status == WorkStatus.Ready || row.Status == WorkStatus.Leased))
                    .Select(static row => row.Id)
                    .FirstOrDefaultAsync(env.Token))
                .Map(static id => Optional(id)))
            .As()
            .Bind(live => live.Flatten().Map(static id => IO.pure(new WriteOutcome<WorkId>(id, Deduplicated: true))).IfNone(() =>
                from id in IO.lift(WorkId.From(Guid.CreateVersion7(at.ToDateTimeOffset())))
                from written in IO.liftAsync(env => db.InsertAsync(
                    new WorkRow(
                        id,
                        queue,
                        partition,
                        WorkStatus.Ready,
                        priority,
                        data.Bytes,
                        data.Kind,
                        maxAttempts,
                        at + delay.IfNone(NodaTime.Duration.Zero),
                        dedupeKey.ValueUnsafe()),
                    token: env.Token))
                select new WriteOutcome<WorkId>(id, Deduplicated: false))));

    internal static Fin<Func<DataConnection, Instant, IO<Option<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, Option<string> partition)
        => Fin.Succ(IO<Option<Lease<EncodedBytes, EncodedBytes>>> (DataConnection db, Instant at) =>
            from lapsed in IO.liftAsync(env => Reopened(Queued(db, queue, partition).Where(row => row.Status == WorkStatus.Leased && row.LeaseUntil <= at), at).UpdateAsync(env.Token))
            from token in IO.lift(Guid () => Guid.CreateVersion7(at.ToDateTimeOffset()))
            from next in IO.liftAsync(env => Queued(db, queue, partition)
                .Where(row => row.Status == WorkStatus.Ready && row.VisibleAt <= at)
                .OrderByDescending(static row => row.Priority)
                .ThenBy(static row => row.VisibleAt)
                .ThenBy(static row => row.Id)
                .FirstOrDefaultAsync(env.Token))
            let claimed = Optional(next).Map(row => new Lease<EncodedBytes, EncodedBytes>(
                queue,
                row.Id,
                row.Partition,
                new DeliveryToken(row.Fence + 1L, token),
                new EncodedBytes(row.DataCodec, row.Data),
                row.Resume,
                row.Attempts + 1,
                at + lease))
            from written in claimed.Traverse(held => IO.liftAsync(env => Claimed(Held(db, queue, held.Id), held, worker, at).UpdateAsync(env.Token))).As()
            select claimed);

    internal static Fin<Func<DataConnection, Instant, IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => Fin.Succ(IO<LeaseOutcome> (DataConnection db, Instant at) =>
            from found in IO
                .liftAsync(env => Held(db, queue, id).Select(static row => new { row.Status, row.Fence, row.Token, row.CancelRequested, row.LeaseUntil }).FirstOrDefaultAsync(env.Token))
                .Map(static row => Optional(row))
            let outcome = found
                .Map(row => (row.Status, Fenced: row.Fence == token.Fence, Matched: row.Token == token.Token, row.CancelRequested, Live: row.LeaseUntil > at) switch {
                    (WorkStatus.Leased, true, true, false, true) => LeaseOutcome.Applied,
                    (WorkStatus.Leased, true, true, true, _) or (WorkStatus.Cancelled, true, _, _, _) => LeaseOutcome.Cancelled,
                    (WorkStatus.Ready or WorkStatus.Leased or WorkStatus.Completed or WorkStatus.DeadLettered or WorkStatus.Cancelled, _, _, _, _) => LeaseOutcome.Lost,
                })
                .IfNone(LeaseOutcome.Lost)
            let held = Held(db, queue, id).Where(static row => row.Status == WorkStatus.Leased)
            from written in outcome switch {
                LeaseOutcome.Applied => IO.liftAsync(env => Advanced(held, action, at).Set(static row => row.HeartbeatAt, at).UpdateAsync(env.Token)),
                LeaseOutcome.Cancelled => IO.liftAsync(env => Vacated(held, static _ => WorkStatus.Cancelled).UpdateAsync(env.Token)),
                LeaseOutcome.Lost or LeaseOutcome.Busy => IO.pure(0),
            }
            select outcome);

    internal static Fin<Func<DataConnection, Instant, IO<bool>>> Release(string queue, WorkId id, ReleaseAction action)
        => Fin.Succ(IO<bool> (DataConnection db, Instant at) => IO
            .liftAsync(env => (action switch {
                ReleaseAction.Cancel => Held(db, queue, id)
                    .Where(static row => row.Status == WorkStatus.Ready || row.Status == WorkStatus.Leased)
                    .Set(static row => row.CancelRequested, static row => row.Status == WorkStatus.Leased)
                    .Set(static row => row.Status, s_cancelled),
                ReleaseAction.Requeue { Delay: var delay } => Held(db, queue, id)
                    .Where(static row => row.Status != WorkStatus.Ready && row.Status != WorkStatus.Leased)
                    .Set(static row => row.Status, WorkStatus.Ready)
                    .Set(static row => row.VisibleAt, at + delay.IfNone(NodaTime.Duration.Zero))
                    .Set(static row => row.Attempts, 0)
                    .Set(static row => row.CancelRequested, value: false),
                ReleaseAction.Reclaim { StaleAfter: var staleAfter } => Reopened(
                    staleAfter
                        .Map(span => at - span)
                        .Fold(
                            Held(db, queue, id).Where(static row => row.Status == WorkStatus.Leased),
                            (rows, silent) => rows.Where(row => row.LeaseUntil <= at || row.HeartbeatAt <= silent)),
                    at),
            }).UpdateAsync(env.Token))
            .Map(static changed => changed > 0));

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

    private static IQueryable<WorkRow> Queued(DataConnection db, string queue, Option<string> partition)
        => partition.Fold(db.GetTable<WorkRow>().Where(row => row.Queue == queue), static (rows, name) => rows.Where(row => row.Partition == name));

    private static IQueryable<WorkRow> Held(DataConnection db, string queue, WorkId id) => db.GetTable<WorkRow>().Where(row => row.Queue == queue && row.Id == id);

    // --- [TRANSITIONS]

    private static IUpdatable<WorkRow> Claimed(IQueryable<WorkRow> ready, Lease<EncodedBytes, EncodedBytes> lease, WorkerId worker, Instant at)
        => ready
            .Set(static row => row.Status, WorkStatus.Leased)
            .Set(static row => row.Attempts, lease.Attempt)
            .Set(static row => row.Fence, lease.Token.Fence)
            .Set(static row => row.Token, lease.Token.Token)
            .Set(static row => row.LeaseUntil, lease.ExpiresAt)
            .Set(static row => row.OwnerHost, worker.Host)
            .Set(static row => row.OwnerPid, worker.ProcessId)
            .Set(static row => row.OwnerStart, worker.ProcessStart)
            .Set(static row => row.HeartbeatAt, at);

    private static IUpdatable<WorkRow> Advanced(IQueryable<WorkRow> held, LeaseAction action, Instant at)
        => action switch {
            LeaseAction.Renew { Extension: var extension } => held.Set(static row => row.LeaseUntil, at + extension),
            LeaseAction.Checkpoint { State: var state } => held.Set(static row => row.Checkpoint, state.Bytes).Set(static row => row.CheckpointCodec, state.Kind),
            LeaseAction.Finish { Outcome: WorkOutcome.Complete } => Vacated(held, static _ => WorkStatus.Completed),
            LeaseAction.Finish { Outcome: WorkOutcome.Retry { Delay: var delay, Detail: var detail } } => detail.Fold(
                Vacated(held, s_reopened).Set(static row => row.VisibleAt, at + delay),
                static (rows, text) => rows.Set(static row => row.Detail, text)),
            LeaseAction.Finish { Outcome: WorkOutcome.DeadLetter { Detail: var detail } } => Vacated(held, static _ => WorkStatus.DeadLettered).Set(static row => row.Detail, detail),
            LeaseAction.Finish { Outcome: WorkOutcome.Cancel } => Vacated(held, static _ => WorkStatus.Cancelled),
        };

    private static IUpdatable<WorkRow> Reopened(IQueryable<WorkRow> leased, Instant at)
        => Vacated(leased, s_reopened).Set(static row => row.VisibleAt, at).Set(static row => row.Fence, static row => row.Fence + 1L);

    private static IUpdatable<WorkRow> Vacated(IQueryable<WorkRow> leased, Expression<Func<WorkRow, WorkStatus>> status)
        => leased
            .Set(static row => row.Status, status)
            .Set(static row => row.Token, default(Guid?))
            .Set(static row => row.LeaseUntil, default(Instant?))
            .Set(static row => row.OwnerHost, default(string))
            .Set(static row => row.OwnerPid, default(int?))
            .Set(static row => row.OwnerStart, default(Instant?));
}
