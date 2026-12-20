using System.Data;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Linq;
using LinqToDB.Mapping;
using LinqToDB;
using NodaTime;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Records;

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

    protected internal override Fin<Execution<WriteOutcome<WorkId>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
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

    protected internal override Fin<Execution<Seq<Lease<EncodedBytes, EncodedBytes>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count,
        Option<string> partition, Option<int> maxActive)
        => Session(
            SqlAccess.Write,
            (db, at) =>
                from admitted in maxActive.IsSome ? Dialect.AcquireLeaseAdmission(db, queue, partition) : unitIO
                from token in IO.lift(Guid () => Guid.CreateVersion7(Instant.Max(at, NodaConstants.UnixEpoch).ToDateTimeOffset()))
                let scoped = partition.Fold(Items(db, queue), static (rows, stated) => rows.Where(row => row.Partition == stated))
                let due = scoped.Where(row => row.VisibleAt <= at)
                let stale = Dialect.Unlocked(due.Where(static row => row.Status == WorkStatus.Leased)).Select(static row => row.Id).AsCte()
                from lapsed in IO.liftAsync(env => Reopened(Items(db, queue, nameof(Lease)).Where(row => stale.Contains(row.Id)), at).UpdateAsync(env.Token))
                let eligible = due.Where(static row => row.Status == WorkStatus.Ready && !row.CancelRequested && row.Attempts < row.MaxAttempts)
                from picked in PickWork(scoped, eligible, at, count, partition, maxActive)
                from leased in picked is []
                    ? IO.pure<WorkRow[]>([])
                    : IO.liftVAsync(env => Items(db, queue, nameof(Lease))
                        .Where(row => Enumerable.Contains(picked, row.Id) && row.Status == WorkStatus.Ready && !row.CancelRequested && row.Attempts < row.MaxAttempts)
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

    protected internal override Fin<Execution<LeaseTransition>> ApplyLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => Session(SqlAccess.Write, (db, at) =>
            from updated in IO.liftVAsync(env => Advanced(
                    Items(db, queue).Where(Matches(id, token)).Where(row => row.Status == WorkStatus.Leased && row.VisibleAt > at),
                    action,
                    at)
                .Set(static row => row.HeartbeatAt, at)
                .UpdateWithOutputAsync(static (_, row) => new { row.CancelRequested, row.VisibleAt, row.Status })
                .ToArrayAsync(env.Token))
            from cancelled in updated is []
                ? IO.liftAsync(env => Items(db, queue).Where(Matches(id, token)).AnyAsync(static row => row.Status == WorkStatus.Cancelled, env.Token))
                : IO.pure(value: false)
            select (updated, cancelled) switch {
                ([var row], _) => new LeaseTransition(
                    row.CancelRequested ? LeaseOutcome.Cancelled : LeaseOutcome.Applied,
                    row.Status is WorkStatus.Leased ? Some(row.VisibleAt) : None),
                ([], true) => new LeaseTransition(LeaseOutcome.Cancelled, None),
                _ => new LeaseTransition(LeaseOutcome.Lost, None),
            },
            Some(IsolationLevel.ReadCommitted))
            .Map(plan => AmbientScope.IsSome ? plan : Execution.Direct(plan.Run()
                    | @catch(static error => StorageFailure.Aborted(error) && StorageReason.Contended.IsCauseOf(error),
                        static _ => IO.pure(new LeaseTransition(LeaseOutcome.Busy, None))),
                static transition => transition.Outcome is LeaseOutcome.Applied or LeaseOutcome.Cancelled ? transition : null));

    protected internal override Fin<Execution<bool>> Release(string queue, WorkId id, ReleaseAction action)
        => Session(SqlAccess.Write, (db, at) => IO
            .liftAsync(env => Released(Items(db, queue).Where(row => row.Id == id), action, at).UpdateAsync(env.Token))
            .Map(static count => count > 0));

    protected internal override Fin<Execution<Seq<WorkItem<EncodedBytes, EncodedBytes>>>> Inspect(string queue, WorkFilter where)
        => Session(SqlAccess.Read, (db, at) => IO
            .liftAsync(env => Filtered(db, queue, at, where).ToArrayAsync(env.Token))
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
                Optional(row.Detail))).Strict()));

    protected internal override Fin<Execution<Seq<WorkSummary>>> InspectSummary(string queue, WorkFilter where)
        => Session(SqlAccess.Read, (db, at) => IO
            .liftAsync(env => Filtered(db, queue, at, where)
                .Select(static row => new {
                    row.Id,
                    row.Partition,
                    row.Status,
                    HasCheckpoint = row.Checkpoint != null && row.CheckpointCodec != null,
                    row.OwnerHost,
                    row.OwnerProcess,
                    row.OwnerStart,
                    row.HeartbeatAt,
                    row.Attempts,
                    row.MaxAttempts,
                    row.Priority,
                    row.VisibleAt,
                    row.UpdatedAt,
                    row.Detail,
                })
                .ToArrayAsync(env.Token))
            .Map(static rows => toSeq(rows).Map(static row => new WorkSummary(
                row.Id,
                row.Partition,
                row.Status,
                row.HasCheckpoint,
                (row.Status, row.OwnerHost, row.OwnerProcess, row.OwnerStart) is (WorkStatus.Leased, { } host, { } process, { } start)
                    ? Some(new WorkerId(host, process, start))
                    : None,
                Optional(row.HeartbeatAt),
                row.Attempts,
                row.MaxAttempts,
                row.Priority,
                row.VisibleAt,
                row.UpdatedAt,
                Optional(row.Detail))).Strict()));

    // --- [WORK]

    private IO<WorkId[]> PickWork(IQueryable<WorkRow> scoped, IQueryable<WorkRow> eligible, Instant at, int count, Option<string> partition, Option<int> maxActive) {
        IQueryable<WorkRow> active = scoped.Where(row => row.Status == WorkStatus.Leased && row.VisibleAt > at);
        return maxActive.Match(
            Some: cap => partition.IsSome
                ? IO.liftAsync(env => active.CountAsync(env.Token)).Bind(taken => Pick(int.Min(count, int.Max(0, cap - taken))))
                : PickAcrossPartitions(cap),
            None: () => Pick(count));

        IO<WorkId[]> Pick(int budget)
            => budget is 0
                ? IO.pure<WorkId[]>([])
                : IO.liftAsync(env => Dialect.Unlocked(OrderedReady(eligible).Take(budget)).Select(static row => row.Id).ToArrayAsync(env.Token));

        IO<WorkId[]> PickAcrossPartitions(int cap)
            => IO.liftAsync(env => active
                    .GroupBy(static row => row.Partition)
                    .Select(static group => new { Partition = group.Key, Count = group.Count() })
                    .ToArrayAsync(env.Token))
                .Bind(totals => +Monad.recur<IO, (Seq<WorkId> Selected, HashMap<string, int> Counts), WorkId[]>(
                    ([], toHashMap(totals.Select(static row => (row.Partition, row.Count)))),
                    state => {
                        string[] full = [.. state.Counts.AsIterable().Where(entry => entry.Value >= cap).Select(static entry => entry.Key)];
                        WorkId[] selected = [.. state.Selected];
                        IQueryable<WorkRow> remaining = full.Length is 0 ? eligible : eligible.Where(row => !Enumerable.Contains(full, row.Partition));
                        IQueryable<WorkRow> candidates = selected.Length is 0 ? remaining : remaining.Where(row => !Enumerable.Contains(selected, row.Id));
                        int take = count - state.Selected.Count;
                        return IO.liftAsync(env => Dialect.Unlocked(OrderedReady(candidates).Take(take))
                                .Select(static row => new { row.Id, row.Partition })
                                .ToArrayAsync(env.Token))
                            .Map(batch => {
                                (Seq<WorkId> picked, HashMap<string, int> capacities) = toSeq(batch).Fold(
                                    state,
                                    (acc, row) => {
                                        int held = acc.Counts.Find(row.Partition).IfNone(0);
                                        return held < cap ? (acc.Selected.Add(row.Id), acc.Counts.AddOrUpdate(row.Partition, held + 1)) : acc;
                                    });
                                return picked.Count >= count || picked.Count - state.Selected.Count == batch.Length
                                    ? Next.Done<(Seq<WorkId> Selected, HashMap<string, int> Counts), WorkId[]>([.. picked])
                                    : Next.Loop<(Seq<WorkId> Selected, HashMap<string, int> Counts), WorkId[]>((picked, capacities));
                            });
                    }));
    }

    private static IQueryable<WorkRow> OrderedReady(IQueryable<WorkRow> rows)
        => rows
            .OrderByDescending(static row => row.Priority)
            .ThenBy(static row => row.VisibleAt)
            .ThenBy(static row => row.Id);

    private static IQueryable<WorkRow> Filtered(DataConnection db, string queue, Instant at, WorkFilter where, [CallerMemberName] string operation = "") {
        WorkStatus[] statuses = [.. where.Statuses.Distinct()];
        IQueryable<WorkRow> source = Items(db, queue, operation);
        IQueryable<WorkRow> rows = statuses.Length is 0 ? source : source.Where(row => Enumerable.Contains(statuses, row.Status));
        IQueryable<WorkRow> identified = where.Id.Fold(rows, static (current, id) => current.Where(row => row.Id == id));
        IQueryable<WorkRow> partitioned = where.Partition.Fold(identified, static (current, partition) => current.Where(row => row.Partition == partition));
        IQueryable<WorkRow> stated = where.Status.Fold(partitioned, static (current, status) => current.Where(row => row.Status == status));
        IQueryable<WorkRow> stale = where.StaleAfter.Map(span => at - span).Fold(stated, static (current, silent) => current.Where(row => row.HeartbeatAt <= silent));
        IQueryable<WorkRow> after = where.After.Fold(stale, static (current, cursor) => current.Where(row => row.Id > cursor));
        IQueryable<WorkRow> updated = where.UpdatedSince.Fold(after, static (current, since) => current.Where(row => row.UpdatedAt >= since));
        return where.Limit.Fold<IQueryable<WorkRow>>(updated.OrderBy(static row => row.Id), static (current, count) => current.Take(count));
    }

    private IO<WorkRow> Queued(DataConnection db, Instant at, WorkRow row) {
        EntityDescriptor entity = db.MappingSchema.GetEntityDescriptor(typeof(WorkRow));
        return IO.lift(WorkRow.Reservation.Traverse(key => entity.Described(key)).As()).Bind(Reserve);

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
            LeaseAction.Renew { Extension: var extension } => Extended(Moved(held, WorkStatus.Leased, at), at + extension),
            LeaseAction.Checkpoint { State: var state, Extension: var extension } => extension.Fold(
                Moved(held, WorkStatus.Leased, at)
                    .Set(static row => row.Checkpoint, state.Bytes.ToArray())
                    .Set(static row => row.CheckpointCodec, state.Kind),
                (update, span) => Extended(update, at + span)),
            LeaseAction.Finish { Outcome: WorkOutcome.Complete } => Moved(held, WorkStatus.Completed, at),
            LeaseAction.Finish { Outcome: WorkOutcome.Retry { Delay: var delay, Detail: var detail } } => Moved(held, WorkStatus.Ready, at)
                .Set(static row => row.VisibleAt, at + delay)
                .Set(static row => row.Detail, detail.ValueUnsafe()),
            LeaseAction.Finish { Outcome: WorkOutcome.DeadLetter { Detail: var detail } } => Moved(held, WorkStatus.DeadLettered, at).Set(static row => row.Detail, detail),
            LeaseAction.Finish { Outcome: WorkOutcome.Cancel } => Moved(held, WorkStatus.Cancelled, at),
        };

    private static IUpdatable<WorkRow> Extended(IUpdatable<WorkRow> item, Instant expiry)
        => item.Set(static row => row.VisibleAt, row => row.VisibleAt > expiry ? row.VisibleAt : expiry);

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
