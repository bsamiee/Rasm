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

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SqlQueue(SqlDialect Dialect, string Name, [CallerMemberName] string Operation = "") {
    // --- [SUBMISSION]

    internal Func<DataConnection, Instant, IO<WriteOutcome<Guid>>> Enqueue(string partition, EncodedBytes data, int priority, int maxAttempts, Option<NodaTime.Duration> delay,
        Option<Dedupe> dedupe)
        => (db, at) =>
            from id in IO.lift(Guid () => Guid.CreateVersion7(Instant.Max(at, NodaConstants.UnixEpoch).ToDateTimeOffset()))
            let dedupeKey = dedupe.Map(static stated => stated.Key).ValueUnsafe()
            from outcome in Queued(
                    db,
                    at,
                    new WorkRow(Name, id, partition, WorkStatus.Ready, priority, at + delay.IfNone(NodaTime.Duration.Zero), at, data.Kind, data.Bytes.ToArray(), maxAttempts) {
                        DedupeKey = dedupeKey,
                        DedupeFor = dedupe.Bind(static stated => stated.For).ToNullable(),
                        HeldKey = dedupeKey,
                    })
                .Map<WriteOutcome<Guid>>(held => held.Id == id ? new WriteOutcome<Guid>.Created(id) : new WriteOutcome<Guid>.Deduplicated(held.Id))
            select outcome;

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
                Operation)[0];
            return +Monad.recur(unit, _ => IO.liftAsync(env => db.QueryToArrayAsync<WorkRow>(sql, env.Token, cells))
                .Map(static found => found.Single())
                .Bind(Resolve));
        }

        IO<Next<Unit, WorkRow>> Resolve(WorkRow held)
            => held.Id == row.Id || held.Holds(at)
                ? IO.pure(Next.Done<Unit, WorkRow>(held))
                : IO.liftAsync(env => Items(db)
                        .Where(spent => spent.Id == held.Id && spent.UpdatedAt == held.UpdatedAt && spent.Status == held.Status && spent.HeldKey == row.HeldKey)
                        .Set(static spent => spent.HeldKey, default(string))
                        .UpdateAsync(env.Token))
                    .Map(static _ => Next.Loop<Unit, WorkRow>(unit));
    }

    // --- [LEASES]

    internal Func<DataConnection, Instant, IO<Seq<Lease<EncodedBytes, EncodedBytes>>>> Lease(WorkerId worker, NodaTime.Duration lease, int count, Option<string> partition,
        Option<int> maxActive)
        => (db, at) =>
            from admitted in maxActive.IsSome ? Dialect.AcquireLeaseAdmission(db, Name, partition) : unitIO
            from token in IO.lift(Guid () => Guid.CreateVersion7(Instant.Max(at, NodaConstants.UnixEpoch).ToDateTimeOffset()))
            let scoped = partition.Fold(Items(db), static (rows, stated) => rows.Where(row => row.Partition == stated))
            let due = scoped.Where(row => row.VisibleAt <= at)
            let stale = Dialect.Unlocked(due.Where(static row => row.Status == WorkStatus.Leased)).Select(static row => row.Id).AsCte()
            from lapsed in IO.liftAsync(env => Reopened(Items(db).Where(row => stale.Contains(row.Id)), at).UpdateAsync(env.Token))
            let eligible = due.Where(static row => row.Status == WorkStatus.Ready && !row.CancelRequested && row.Attempts < row.MaxAttempts)
            from picked in PickWork(scoped, eligible, at, count, partition, maxActive)
            from leased in picked is []
                ? IO.pure<WorkRow[]>([])
                : IO.liftVAsync(env => Items(db)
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
            select toSeq(picked.Join(leased, static id => id, static row => row.Id, (_, row) => row.Held(token))).Strict();

    private IO<Guid[]> PickWork(IQueryable<WorkRow> scoped, IQueryable<WorkRow> eligible, Instant at, int count, Option<string> partition, Option<int> maxActive) {
        IQueryable<WorkRow> active = scoped.Where(row => row.Status == WorkStatus.Leased && row.VisibleAt > at);
        return maxActive.Match(
            Some: cap => partition.IsSome
                ? IO.liftAsync(env => active.CountAsync(env.Token)).Bind(taken => Pick(int.Min(count, int.Max(0, cap - taken))))
                : PickAcrossPartitions(cap),
            None: () => Pick(count));

        IO<Guid[]> Pick(int budget)
            => budget is 0
                ? IO.pure<Guid[]>([])
                : IO.liftAsync(env => Dialect.Unlocked(OrderedReady(eligible).Take(budget)).Select(static row => row.Id).ToArrayAsync(env.Token));

        IO<Guid[]> PickAcrossPartitions(int cap)
            => IO.liftAsync(env => active
                    .GroupBy(static row => row.Partition)
                    .Select(static group => new { Partition = group.Key, Count = group.Count() })
                    .ToArrayAsync(env.Token))
                .Bind(totals => +Monad.recur<IO, (Seq<Guid> Selected, HashMap<string, int> Counts), Guid[]>(
                    ([], toHashMap(totals.Select(static row => (row.Partition, row.Count)))),
                    state => {
                        string[] full = [.. state.Counts.AsIterable().Where(entry => entry.Value >= cap).Select(static entry => entry.Key)];
                        Guid[] selected = [.. state.Selected];
                        IQueryable<WorkRow> remaining = full.Length is 0 ? eligible : eligible.Where(row => !Enumerable.Contains(full, row.Partition));
                        IQueryable<WorkRow> candidates = selected.Length is 0 ? remaining : remaining.Where(row => !Enumerable.Contains(selected, row.Id));
                        int take = count - state.Selected.Count;
                        return IO.liftAsync(env => Dialect.Unlocked(OrderedReady(candidates).Take(take))
                                .Select(static row => new { row.Id, row.Partition })
                                .ToArrayAsync(env.Token))
                            .Map(batch => {
                                (Seq<Guid> picked, HashMap<string, int> capacities) = toSeq(batch).Fold(
                                    state,
                                    (acc, row) => {
                                        int held = acc.Counts.Find(row.Partition).IfNone(0);
                                        return held < cap ? (acc.Selected.Add(row.Id), acc.Counts.AddOrUpdate(row.Partition, held + 1)) : acc;
                                    });
                                return picked.Count >= count || picked.Count - state.Selected.Count == batch.Length
                                    ? Next.Done<(Seq<Guid> Selected, HashMap<string, int> Counts), Guid[]>([.. picked])
                                    : Next.Loop<(Seq<Guid> Selected, HashMap<string, int> Counts), Guid[]>((picked, capacities));
                            });
                    }));
    }

    private static IQueryable<WorkRow> OrderedReady(IQueryable<WorkRow> rows)
        => rows
            .OrderByDescending(static row => row.Priority)
            .ThenBy(static row => row.VisibleAt)
            .ThenBy(static row => row.Id);

    internal Func<DataConnection, Instant, IO<LeaseTransition>> Apply(Guid id, DeliveryToken token, LeaseUpdate update)
        => (db, at) =>
            from updated in IO.liftVAsync(env => Updated(
                    Items(db).Where(Matches(id, token)).Where(row => row.Status == WorkStatus.Leased && row.VisibleAt > at),
                    update,
                    at)
                .UpdateWithOutputAsync(static (_, row) => new { row.CancelRequested, row.VisibleAt, row.Status })
                .ToArrayAsync(env.Token))
            from cancelled in updated is []
                ? IO.liftAsync(env => Items(db).Where(Matches(id, token)).AnyAsync(static row => row.Status == WorkStatus.Cancelled, env.Token))
                : IO.pure(value: false)
            select (updated, cancelled) switch {
                ([var row], _) => new LeaseTransition(
                    row.CancelRequested ? LeaseOutcome.Cancelled : LeaseOutcome.Applied,
                    row.Status is WorkStatus.Leased ? Some(row.VisibleAt) : None),
                ([], true) => new LeaseTransition(LeaseOutcome.Cancelled, None),
                _ => new LeaseTransition(LeaseOutcome.Lost, None),
            };

    internal Func<DataConnection, Instant, IO<bool>> Release(Guid id, ReleaseAction action)
        => (db, at) => IO
            .liftAsync(env => Released(Items(db).Where(row => row.Id == id), action, at).UpdateAsync(env.Token))
            .Map(static count => count > 0);

    // --- [INSPECTION]

    internal Func<DataConnection, Instant, IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>> Inspect(WorkFilter filter)
        => (db, at) => IO
            .liftAsync(env => Filtered(db, at, filter).ToArrayAsync(env.Token))
            .Map(static rows => toSeq(rows).Map(static row => row.Described()).Strict());

    internal Func<DataConnection, Instant, IO<Seq<WorkItem<Unit, Unit>>>> Summarize(WorkFilter filter)
        => (db, at) => IO
            .liftAsync(env => Filtered(db, at, filter)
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
            .Map(static rows => toSeq(rows).Map(static row => new WorkItem<Unit, Unit>(
                row.Id,
                row.Partition,
                row.Status,
                unit,
                row.HasCheckpoint ? Some(unit) : None,
                (row.Status, row.OwnerHost, row.OwnerProcess, row.OwnerStart) is (WorkStatus.Leased, { } host, { } process, { } start)
                    ? Some(new WorkerId(host, process, start))
                    : None,
                Optional(row.HeartbeatAt),
                row.Attempts,
                row.MaxAttempts,
                row.Priority,
                row.VisibleAt,
                row.UpdatedAt,
                Optional(row.Detail))).Strict());

    private IQueryable<WorkRow> Filtered(DataConnection db, Instant at, WorkFilter filter) {
        WorkStatus[] statuses = [.. filter.Status.Distinct()];
        IQueryable<WorkRow> source = Items(db);
        IQueryable<WorkRow> rows = statuses.Length is 0 ? source : source.Where(row => Enumerable.Contains(statuses, row.Status));
        IQueryable<WorkRow> identified = filter.Id.Fold(rows, static (current, id) => current.Where(row => row.Id == id));
        IQueryable<WorkRow> partitioned = filter.Partition.Fold(identified, static (current, partition) => current.Where(row => row.Partition == partition));
        IQueryable<WorkRow> stale = filter.StaleAfter.Map(span => at - span).Fold(partitioned, static (current, silent) => current.Where(row => row.HeartbeatAt <= silent));
        IQueryable<WorkRow> after = filter.After.Fold(stale, static (current, cursor) => current.Where(row => row.Id > cursor));
        IQueryable<WorkRow> updated = filter.UpdatedSince.Fold(after, static (current, since) => current.Where(row => row.UpdatedAt >= since));
        return filter.Limit.Fold<IQueryable<WorkRow>>(updated.OrderBy(static row => row.Id), static (current, count) => current.Take(count));
    }

    private IQueryable<WorkRow> Items(DataConnection db) {
        string name = Name;
        return db.GetTable<WorkRow>().TagQuery(Operation).Where(row => row.Queue == name);
    }

    // --- [TRANSITIONS]

    private static IUpdatable<WorkRow> Moved(IQueryable<WorkRow> rows, WorkStatus next, Instant at)
        => rows
            .Set(
                static row => row.Status,
                row => row.CancelRequested ? WorkStatus.Cancelled : next == WorkStatus.Ready && row.Attempts >= row.MaxAttempts ? WorkStatus.DeadLettered : next)
            .Set(static row => row.UpdatedAt, at);

    private static IUpdatable<WorkRow> Reopened(IQueryable<WorkRow> leased, Instant at)
        => Moved(leased, WorkStatus.Ready, at).Set(static row => row.Fence, static row => row.Fence + 1).Set(static row => row.VisibleAt, at);

    private static IUpdatable<WorkRow> Updated(IQueryable<WorkRow> held, LeaseUpdate update, Instant at) {
        IUpdatable<WorkRow> moved = Moved(held, update.Outcome.Map(static outcome => outcome.Status).IfNone(WorkStatus.Leased), at).Set(static row => row.HeartbeatAt, at);
        IUpdatable<WorkRow> saved = update.Checkpoint.Fold(moved, static (item, state) => item
            .Set(static row => row.Checkpoint, state.Bytes.ToArray())
            .Set(static row => row.CheckpointCodec, state.Kind));
        IUpdatable<WorkRow> extended = update.Extension.Map(span => at + span)
            .Fold(saved, static (item, expiry) => item.Set(static row => row.VisibleAt, row => row.VisibleAt > expiry ? row.VisibleAt : expiry));
        return update.Outcome.Fold(extended, (item, outcome) => outcome.Status switch {
            WorkStatus.Ready => item.Set(static row => row.VisibleAt, at + outcome.Delay).Set(static row => row.Detail, outcome.Detail.ValueUnsafe()),
            WorkStatus.DeadLettered => item.Set(static row => row.Detail, outcome.Detail.ValueUnsafe()),
            WorkStatus.Completed or WorkStatus.Cancelled or WorkStatus.Leased => item,
        });
    }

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
            ReleaseAction.Prioritize { Priority: var priority } => item
                .Where(static row => row.Status == WorkStatus.Ready || row.Status == WorkStatus.Leased)
                .Set(static row => row.Priority, priority)
                .Set(static row => row.UpdatedAt, at),
        };

    private static Expression<Func<WorkRow, bool>> Matches(Guid id, DeliveryToken token) => row => row.Id == id && row.Fence == token.Fence && row.Token == token.Token;
}
