using System.Data;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Linq;
using LinqToDB.Mapping;
using NodaTime;

namespace Rasm.Data.Records;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record WorkRow(string Queue, WorkId Id, string Partition, WorkStatus Status, int Priority, Instant VisibleAt, Instant UpdatedAt, CodecKind DataCodec, byte[] Data,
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
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract partial class SqlInterpreter {

    // --- [QUEUES]

    protected internal override Fin<IO<IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<Dedupe> dedupe)
        => Session(SqlAccess.Write, (db, at) =>
            from id in IO.lift(() => WorkId.From(Guid.CreateVersion7(Instant.Max(at, NodaConstants.UnixEpoch).ToDateTimeOffset())))
            let dedupeKey = dedupe.Map(static stated => stated.Key).ValueUnsafe()
            from outcome in Queued(
                    db,
                    at,
                    new WorkRow(queue, id, partition, WorkStatus.Ready, priority, at + delay.IfNone(NodaTime.Duration.Zero), at, data.Kind, data.Bytes.ToArray(), maxAttempts) {
                        DedupeKey = dedupeKey,
                        DedupeFor = dedupe.Bind(static stated => stated.For).ToNullable(),
                        HeldKey = dedupeKey,
                    })
                .Map<WriteOutcome<WorkId>>(held => held.Id == id ? new WriteOutcome<WorkId>.Created(id) : new WriteOutcome<WorkId>.Deduplicated(held.Id))
            select outcome,
            Some(IsolationLevel.ReadCommitted));

    protected internal override Fin<IO<IO<Seq<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count,
        Option<string> partition)
        => Session(
            SqlAccess.Write,
            (db, at) =>
                from token in IO.lift(Guid () => Guid.CreateVersion7(Instant.Max(at, NodaConstants.UnixEpoch).ToDateTimeOffset()))
                let due = partition.Fold(
                    Items(db, queue).Where(row => row.VisibleAt <= at),
                    static (rows, stated) => rows.Where(row => row.Partition == stated))
                let stale = Dialect.Unlocked(due.Where(static row => row.Status == WorkStatus.Leased)).Select(static row => row.Id).AsCte()
                from lapsed in IO.liftAsync(env => Reopened(Items(db, queue, nameof(Lease)).Where(row => stale.Contains(row.Id)), at).UpdateAsync(env.Token))
                let next = due
                    .Where(static row => row.Status == WorkStatus.Ready)
                    .OrderByDescending(static row => row.Priority)
                    .ThenBy(static row => row.VisibleAt)
                    .ThenBy(static row => row.Id)
                    .Take(count)
                from picked in IO.liftAsync(env => Dialect.Unlocked(next).Select(static row => row.Id).ToArrayAsync(env.Token))
                from leased in picked is []
                    ? IO.pure<WorkRow[]>([])
                    : IO.liftVAsync(env => Items(db, queue, nameof(Lease))
                        .Where(row => Enumerable.Contains(picked, row.Id))
                        .Set(static row => row.Status, WorkStatus.Leased)
                        .Set(static row => row.Attempts, static row => row.Attempts + 1)
                        .Set(static row => row.Fence, static row => row.Fence + 1)
                        .Set(static row => row.Token, token)
                        .Set(static row => row.OwnerHost, worker.Host)
                        .Set(static row => row.OwnerProcess, worker.ProcessId)
                        .Set(static row => row.OwnerStart, worker.ProcessStart)
                        .Set(static row => row.VisibleAt, at + lease)
                        .Set(static row => row.HeartbeatAt, at)
                        .Set(static row => row.UpdatedAt, at)
                        .UpdateWithOutputAsync(static (_, row) => row)
                        .ToArrayAsync(env.Token))
                select toSeq(picked.Join(leased, static id => id, static row => row.Id, (_, row) => new Lease<EncodedBytes, EncodedBytes>(
                    row.Queue,
                    row.Id,
                    row.Partition,
                    new DeliveryToken(row.Fence, token),
                    new EncodedBytes(row.DataCodec, row.Data),
                    row.Resume,
                    row.Attempts,
                    row.VisibleAt))).Strict(),
            Some(IsolationLevel.ReadCommitted));

    protected internal override Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => Session(SqlAccess.Write, (db, at) =>
            from cancelled in IO.liftVAsync(env => Advanced(
                    Items(db, queue).Where(Matches(id, token)).Where(row => row.Status == WorkStatus.Leased && row.VisibleAt > at),
                    action,
                    at)
                .Set(static row => row.HeartbeatAt, at)
                .UpdateWithOutputAsync(static (_, row) => row.CancelRequested)
                .ToArrayAsync(env.Token))
            from fenced in cancelled is []
                ? IO.liftAsync(env => Items(db, queue)
                    .Where(Matches(id, token))
                    .Select(static row => row.Status)
                    .ToArrayAsync(env.Token))
                : IO.pure<WorkStatus[]>([])
            select (cancelled, fenced) switch {
                ([false], _) => LeaseOutcome.Applied,
                ([true], _) or (_, [WorkStatus.Cancelled]) => LeaseOutcome.Cancelled,
                _ => LeaseOutcome.Lost,
            })
            .Map(static stage => stage | @catch(DataReason.Contended.IsCauseOf, static _ => IO.pure(IO.pure(LeaseOutcome.Busy))));

    protected internal override Fin<IO<IO<bool>>> Release(string queue, WorkId id, ReleaseAction action)
        => Session(SqlAccess.Write, (db, at) => IO
            .liftAsync(env => Released(Items(db, queue).Where(row => row.Id == id), action, at).UpdateAsync(env.Token))
            .Map(static count => count > 0));

    protected internal override Fin<IO<IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, WorkFilter where)
        => Session(SqlAccess.Read, (db, at) => IO
            .liftAsync(env => where.Limit
                .Fold(
                    where.UpdatedSince.Fold(
                        where.After.Fold(
                            where.StaleAfter.Map(span => at - span).Fold(
                                where.Status.Fold(
                                    where.Id.Fold(Items(db, queue), static (rows, id) => rows.Where(row => row.Id == id)),
                                    static (rows, status) => rows.Where(row => row.Status == status)),
                                static (rows, silent) => rows.Where(row => row.HeartbeatAt <= silent)),
                            static (rows, after) => rows.Where(row => row.Id > after)),
                        static (rows, since) => rows.Where(row => row.UpdatedAt >= since))
                        .OrderBy(static row => row.Id)
                        .AsQueryable(),
                    static (rows, count) => rows.Take(count))
                .ToArrayAsync(env.Token))
            .Map(static rows => toSeq(rows).Map(static row => new WorkItem<EncodedBytes, EncodedBytes>(
                row.Id,
                row.Partition,
                row.Status,
                new EncodedBytes(row.DataCodec, row.Data),
                row.Resume,
                row.Owner,
                Optional(row.HeartbeatAt),
                row.Attempts,
                row.MaxAttempts,
                row.Priority,
                row.VisibleAt,
                row.UpdatedAt,
                Optional(row.Detail)))));

    // --- [WORK]

    private IO<WorkRow> Queued(DataConnection db, Instant at, WorkRow row) {
        EntityDescriptor entity = db.MappingSchema.GetEntityDescriptor(typeof(WorkRow));
        return IO.lift(WorkRow.Reservation.Traverse(key => entity.Described(key.MemberName)).As()).Bind(Reserve);

        IO<WorkRow> Reserve(Seq<ColumnDescriptor> keys) {
            Upsert<WorkRow> work = new(db, keys);
            Seq<string> returned = Seq(nameof(row.Id), nameof(row.Status), nameof(row.UpdatedAt), nameof(row.DedupeFor)).Map(work.Quoted);
            (string sql, DataParameter[] cells) = work.Into(
                Seq(row),
                Some(Dialect.Existing(work.Quoted(nameof(row.HeldKey)))),
                Some($"RETURNING {string.Join(", ", returned)}"),
                nameof(Enqueue))[0];
            return +Monad.recur(unit, _ => IO.liftAsync(env => db.QueryToArrayAsync<WorkRow>(sql, env.Token, cells))
                .Map(static found => found.Single())
                .Bind(Resolve));
        }

        IO<Next<Unit, WorkRow>> Resolve(WorkRow held)
            => held.Id == row.Id || held.Holds(at)
                ? IO.pure(Next.Done<Unit, WorkRow>(held))
                : IO.liftAsync(env => Items(db, row.Queue, nameof(Enqueue))
                        .Where(spent => spent.Id == held.Id && spent.UpdatedAt == held.UpdatedAt && spent.Status == held.Status && spent.HeldKey == row.HeldKey)
                        .Set(static spent => spent.HeldKey, default(string))
                        .UpdateAsync(env.Token))
                    .Map(static _ => Next.Loop<Unit, WorkRow>(unit));
    }

    private static IUpdatable<WorkRow> Moved(IQueryable<WorkRow> rows, WorkStatus next, Instant at)
        => rows
            .Set(
                static row => row.Status,
                row => row.CancelRequested ? WorkStatus.Cancelled : next == WorkStatus.Ready && row.Attempts >= row.MaxAttempts ? WorkStatus.DeadLettered : next)
            .Set(static row => row.UpdatedAt, at);

    private static IUpdatable<WorkRow> Reopened(IQueryable<WorkRow> leased, Instant at)
        => Moved(leased, WorkStatus.Ready, at).Set(static row => row.Fence, static row => row.Fence + 1).Set(static row => row.VisibleAt, at);

    private static IUpdatable<WorkRow> Advanced(IQueryable<WorkRow> held, LeaseAction action, Instant at)
        => action switch {
            LeaseAction.Renew { Extension: var extension } => Moved(held, WorkStatus.Leased, at).Set(static row => row.VisibleAt, at + extension),
            LeaseAction.Checkpoint { State: var state } => Moved(held, WorkStatus.Leased, at)
                .Set(static row => row.Checkpoint, state.Bytes.ToArray())
                .Set(static row => row.CheckpointCodec, state.Kind),
            LeaseAction.Finish { Outcome: WorkOutcome.Complete } => Moved(held, WorkStatus.Completed, at),
            LeaseAction.Finish { Outcome: WorkOutcome.Retry { Delay: var delay, Detail: var detail } } => Moved(held, WorkStatus.Ready, at)
                .Set(static row => row.VisibleAt, at + delay)
                .Set(static row => row.Detail, detail.ValueUnsafe()),
            LeaseAction.Finish { Outcome: WorkOutcome.DeadLetter { Detail: var detail } } => Moved(held, WorkStatus.DeadLettered, at).Set(static row => row.Detail, detail),
            LeaseAction.Finish { Outcome: WorkOutcome.Cancel } => Moved(held, WorkStatus.Cancelled, at),
        };

    private static IUpdatable<WorkRow> Released(IQueryable<WorkRow> item, ReleaseAction action, Instant at)
        => action switch {
            ReleaseAction.Cancel => item
                .Where(static row => row.Status == WorkStatus.Ready || row.Status == WorkStatus.Leased)
                .Set(static row => row.CancelRequested, value: true)
                .Set(static row => row.Status, static row => row.Status == WorkStatus.Ready ? WorkStatus.Cancelled : WorkStatus.Leased)
                .Set(static row => row.UpdatedAt, at),
            ReleaseAction.Requeue { Delay: var delay } => item
                .Where(static row => row.Status != WorkStatus.Ready && row.Status != WorkStatus.Leased)
                .Set(static row => row.CancelRequested, value: false)
                .Set(static row => row.Status, WorkStatus.Ready)
                .Set(static row => row.Attempts, 0)
                .Set(static row => row.HeldKey, static row => row.DedupeKey)
                .Set(static row => row.VisibleAt, at + delay.IfNone(NodaTime.Duration.Zero))
                .Set(static row => row.UpdatedAt, at),
            ReleaseAction.Reclaim { StaleAfter: var staleAfter } => Reopened(
                staleAfter
                    .Map(span => at - span)
                    .Fold(
                        item.Where(static row => row.Status == WorkStatus.Leased),
                        (rows, silent) => rows.Where(row => row.VisibleAt <= at || row.HeartbeatAt <= silent)),
                at),
        };

    private static IQueryable<WorkRow> Items(DataConnection db, string queue, [CallerMemberName] string operation = "") => db.GetTable<WorkRow>().TagQuery(operation).Where(row => row.Queue == queue);

    private static Expression<Func<WorkRow, bool>> Matches(WorkId id, DeliveryToken token) => row => row.Id == id && row.Fence == token.Fence && row.Token == token.Token;
}
