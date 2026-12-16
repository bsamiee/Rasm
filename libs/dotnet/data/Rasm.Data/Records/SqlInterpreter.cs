using System.Collections.Generic;
using System.Data;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using System.Text;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Linq;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Data.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SqlAccess {
    Read,
    Write,
    Direct,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record CellRow<TCell>(string Scope, string Key, Revision Revision, int? SchemaVersion, CodecKind Codec, string? Json, byte[]? Bytes, Instant UpdatedAt,
    Instant? ExpiresAt) {
    internal EncodedBytes Content => new(Codec, Json is { } json ? Encoding.UTF8.GetBytes(json) : Bytes ?? []);
}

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

    internal Option<WorkerId> Owner
        => (Status, OwnerHost, OwnerProcess, OwnerStart) is (WorkStatus.Leased, { } host, { } process, { } start) ? new WorkerId(host, process, start) : None;

    internal bool Holds(Instant at)
        => Status is WorkStatus.Ready or WorkStatus.Leased || DedupeFor is { } duration && duration > NodaTime.Duration.Zero && at - UpdatedAt < duration;
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class SqlInterpreter(IO<Instant> now, SqlDialect dialect, IAsyncDisposable resources, Option<(DataConnection Db, Scope Scope)> ambient) : StoreInterpreter(now) {
    private static readonly UTF8Encoding s_json = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    // --- [LIFECYCLE]

    protected SqlDialect Dialect { get; } = dialect;

    protected abstract MappingSchema Mapping { get; }

    protected internal override StoreCapabilities Capabilities
        => StoreCapabilities.ReadTransaction | StoreCapabilities.WriteTransaction | StoreCapabilities.InteractiveTransaction
            | StoreCapabilities.Documents | StoreCapabilities.DeleteDocument | StoreCapabilities.Values
            | StoreCapabilities.Rows | StoreCapabilities.MutateRows | StoreCapabilities.Queues;

    public override async ValueTask DisposeAsync() {
        await ambient.Match(Some: static _ => ValueTask.CompletedTask, None: resources.DisposeAsync).ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
        GC.SuppressFinalize(this);
    }

    // --- [ENGINE]

    protected abstract IO<T> Opened<T>(SqlAccess access, Option<IsolationLevel> isolation, Func<DataConnection, IO<T>> body);

    protected abstract StoreInterpreter Joined(IO<Instant> now, DataConnection db, Scope scope);

    protected Error Faulted(Error error)
        => error.Is(Errors.TimedOut)
            ? Fault.Of(DataReason.Unavailable, GetType(), inner: error)
            : Dialect.MapFault(error) is var mapped && !ReferenceEquals(mapped, error)
                ? mapped
                : error.Exception.Bind(SqlTables.LinqFault).Map<Error>(found => Fault.Of(found.Reason, found.Subject, inner: error)).IfNone(error);

    // --- [SESSIONS]

    public Fin<IO<IO<T>>> Session<T>(SqlAccess access, Func<DataConnection, Instant, IO<T>> body, Option<IsolationLevel> isolation = default, Option<Scope> scope = default) {
        Option<Scope> current = ambient.Map(static held => held.Scope) || scope;
        return Fault
            .Unless(
                current.ForAll(held => (access, held) is (SqlAccess.Read, Scope.ReadTransaction or Scope.WriteTransaction) or (SqlAccess.Write, Scope.WriteTransaction)),
                DataReason.Unsupported,
                (Engine: GetType(), Access: access, Scope: current))
            .Map(_ => ambient
                .Match(
                    Some: held => Now.Bind(at => body(held.Db, at)),
                    None: () => Opened(access, isolation, db => Now.Bind(at => body(db, at))))
                .MapFail(Faulted)
                .Staged());
    }

    protected internal override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan) {
        Fin<(SqlAccess Access, IsolationLevel Isolation)> entered = Fault
            .Unless(ambient.IsNone, DataReason.Invalid, (Engine: GetType(), Scope: scope, Ambient: ambient.Map(static held => held.Scope)))
            .Bind(Fin<(SqlAccess Access, IsolationLevel Isolation)> (_) => scope switch {
                Scope.ReadTransaction { Isolation: var isolation } => (SqlAccess.Read, isolation),
                Scope.WriteTransaction { Isolation: var isolation } => (SqlAccess.Write, isolation),
                Scope.Batch => Fault.Of(DataReason.Unsupported, (Engine: GetType(), Scope: scope)),
            });
        return IO.lift(entered).Bind(Run).MapFail(Faulted);

        IO<TResult> Run((SqlAccess Access, IsolationLevel Isolation) held)
            => Opened(held.Access, Some(held.Isolation), Execute);

        IO<TResult> Execute(DataConnection db)
            => from at in Now
               from stage in IO.lift(() => plan(Joined(IO.pure(at), db, scope)))
               from read in stage
               from result in read
               select result;
    }

    protected internal override Fin<IO<IO<TResult>>> RunInteractiveTransaction<TResult>(IsolationLevel isolation, Func<StoreInterpreter, IO<TResult>> work)
        => Fault
            .Unless(ambient.IsNone, DataReason.Invalid, (Engine: GetType(), Scope: ambient.Map(static held => held.Scope)))
            .Map(_ => Opened(
                    SqlAccess.Write,
                    Some(isolation),
                    db => Now.Bind(at => work(Joined(IO.pure(at), db, new Scope.WriteTransaction(isolation)))))
                .MapFail(Faulted)
                .Staged());

    // --- [SCHEMA]

    public static StoreSchema Owned(StoreSchema schema, SqlDialect dialect)
        => schema
            .Entity(Celled<Stored<EncodedBytes>>($"{dialect.TablePrefix}documents", dialect), Noticed(dialect, static (CellRow<Stored<EncodedBytes>> row) => row.Scope))
            .Entity(Celled<EncodedBytes>($"{dialect.TablePrefix}values", dialect), Noticed(dialect, static (CellRow<EncodedBytes> row) => row.Scope))
            .Entity(
                map => map
                    .HasAttribute(Named($"{dialect.TablePrefix}work", dialect))
                    .HasPrimaryKey(static row => row.Queue, 0)
                    .HasPrimaryKey(static row => row.Id, 1),
                [
                    new SchemaSpec<WorkRow>.Index(
                        $"{dialect.TablePrefix}work_held",
                        IndexKind.Unique,
                        WorkRow.Reservation),
                    new SchemaSpec<WorkRow>.Index(
                        $"{dialect.TablePrefix}work_live",
                        IndexKind.BTree,
                        [
                            ColumnRef.Of(static (WorkRow row) => row.Queue),
                            ColumnRef.Of(static (WorkRow row) => row.Status),
                            ColumnRef.Of(static (WorkRow row) => row.Priority),
                            ColumnRef.Of(static (WorkRow row) => row.VisibleAt),
                            ColumnRef.Of(static (WorkRow row) => row.Id),
                        ],
                        Filter.Compare(static (WorkRow row) => row.Status, WorkStatus.Ready) | Filter.Compare(static (WorkRow row) => row.Status, WorkStatus.Leased),
                        Descending: [ColumnRef.Of(static (WorkRow row) => row.Priority)]),
                    new SchemaSpec<WorkRow>.Check($"{dialect.TablePrefix}work_status", Filter.In(static (WorkRow row) => row.Status, toSeq(Enum.GetValues<WorkStatus>()))),
                    new SchemaSpec<WorkRow>.Traffic(Workload.Hot),
                    .. Noticed(dialect, static row => row.Queue, ColumnRef.Of(static (WorkRow row) => row.Status)),
                ]);

    private static Seq<SchemaSpec<TRow>> Noticed<TRow>(SqlDialect dialect, Expression<Func<TRow, string>> channel, params Seq<ColumnRef<TRow>> of) where TRow : class
        => dialect.EmitNotices ? [new SchemaSpec<TRow>.Notices(ColumnRef.Of(channel), of)] : [];

    private static TableAttribute Named(string table, SqlDialect dialect) => new(table) { Schema = dialect.DatabaseSchema.ValueUnsafe(), IsColumnAttributeRequired = false };

    private static Action<EntityMappingBuilder<CellRow<TCell>>> Celled<TCell>(string table, SqlDialect dialect)
        => map => map
            .HasAttribute(Named(table, dialect))
            .HasPrimaryKey(static row => row.Scope, 0)
            .HasPrimaryKey(static row => row.Key, 1)
            .Property(static row => row.Json).HasDataType(DataType.Json);

    // --- [DOCUMENTS]

    protected internal override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => Got<Stored<EncodedBytes>, Stored<EncodedBytes>>(
            collection,
            key,
            static (row, content) => new Stored<EncodedBytes>(row.Key, content, row.Revision, row.UpdatedAt, content.Bytes.Length, Optional(row.SchemaVersion)));

    protected internal override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Put<Stored<EncodedBytes>>(collection, key, content, version, None, when);

    protected internal override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when) => Drop<Stored<EncodedBytes>>(collection, key, when);

    protected internal override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page)
        => Session(SqlAccess.Read, (db, at) => IO
            .liftAsync(env => Paged<Stored<EncodedBytes>>(db, collection, at, page)
                .Select(static row => new { row.Key, row.Revision, row.UpdatedAt, row.SchemaVersion, ByteCount = SqlFunctions.ByteCount(row.Json, row.Bytes) })
                .ToArrayAsync(env.Token))
            .Map(static rows => toSeq(rows).Map(static row => new Stored<Unit>(row.Key, unit, row.Revision, row.UpdatedAt, row.ByteCount, Optional(row.SchemaVersion)))));

    // --- [VALUES]

    protected internal override Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key)
        => Got<EncodedBytes, (EncodedBytes Value, Revision Revision)>(keyspace, key, static (row, content) => (content, row.Revision));

    protected internal override Fin<IO<IO<Revision>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Fault
            .Unless(expiry.ForAll(static span => span > NodaTime.Duration.Zero), DataReason.Invalid, (Keyspace: keyspace, Key: key, Expiry: expiry))
            .Bind(_ => Put<EncodedBytes>(keyspace, key, value, None, expiry, when));

    protected internal override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when) => Drop<EncodedBytes>(keyspace, key, when);

    protected internal override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Page page)
        => Session(SqlAccess.Read, (db, at) => IO
            .liftAsync(env => Paged<EncodedBytes>(db, keyspace, at, page).Select(static row => row.Key).ToArrayAsync(env.Token))
            .Map(static keys => toSeq(keys)));

    // --- [CELLS]

    private Fin<IO<IO<Option<T>>>> Got<TCell, T>(string scope, string key, Func<CellRow<TCell>, EncodedBytes, T> read)
        => Session(SqlAccess.Read, (db, at) => IO
            .liftAsync(env => Cells<TCell>(db, scope, at).FirstOrDefaultAsync(row => row.Key == key, env.Token))
            .Map(found => Optional(found).Map(row => read(row, row.Content))));

    private Fin<IO<IO<Revision>>> Put<TCell>(string scope, string key, EncodedBytes content, Option<int> version, Option<NodaTime.Duration> expiry, Option<Precondition> when)
        => from stated in (Pinned(when), Textual(content, (scope, key))).Apply(static (pinned, json) => (pinned, json)).As()
           from plan in Session(SqlAccess.Write, (db, at) =>
               from next in IO.lift(() => Revision.Next(at))
               from count in Stored(
                   db,
                   new CellRow<TCell>(
                       scope,
                       key,
                       next,
                       version.ToNullable(),
                       content.Kind,
                       stated.json.ValueUnsafe(),
                       stated.json.IsSome ? null : content.Bytes.ToArray(),
                       at,
                       expiry.Map(span => at + span).ToNullable()),
                   when,
                   stated.pinned)
               from revision in count > 0 ? IO.pure(next) : Unmet<TCell, Revision>(db, scope, key, at, when)
               select revision)
           select plan;

    private static IO<int> Stored<TCell>(DataConnection db, CellRow<TCell> row, Option<Precondition> when, Option<Revision> pinned)
        => when.Match(
            None: () => IO.liftAsync(env => db.GetTable<CellRow<TCell>>().UpsertAsync(row, env.Token)),
            Some: stated => stated switch {
                Precondition.Absent => IO.liftAsync(env => db.GetTable<CellRow<TCell>>().UpsertAsync(
                    row,
                    static spec => spec.Update(static update => update.When(static (stored, incoming) => stored.ExpiresAt <= incoming.UpdatedAt)),
                    env.Token)),
                Precondition.Exists or Precondition.Matching or Precondition.AtVersion => IO.liftAsync(env => Cells<TCell>(db, row.Scope, row.UpdatedAt, pinned, nameof(Put))
                    .Where(stored => stored.Key == row.Key)
                    .Set(static stored => stored.Revision, row.Revision)
                    .Set(static stored => stored.SchemaVersion, row.SchemaVersion)
                    .Set(static stored => stored.Codec, row.Codec)
                    .Set(static stored => stored.Json, row.Json)
                    .Set(static stored => stored.Bytes, row.Bytes)
                    .Set(static stored => stored.UpdatedAt, row.UpdatedAt)
                    .Set(static stored => stored.ExpiresAt, row.ExpiresAt)
                    .UpdateAsync(env.Token)),
            });

    private Fin<IO<IO<bool>>> Drop<TCell>(string scope, string key, Option<Precondition> when)
        => from allowed in Precondition.Deleting(when)
           from pinned in Pinned(when)
           from plan in Session(SqlAccess.Write, (db, at) =>
               from count in IO.liftAsync(env => Cells<TCell>(db, scope, at, pinned).Where(row => row.Key == key).DeleteAsync(env.Token))
               from removed in count is 0 && when.IsSome ? Unmet<TCell, bool>(db, scope, key, at, when) : IO.pure(count > 0)
               select removed)
           select plan;

    private static IO<T> Unmet<TCell, T>(DataConnection db, string scope, string key, Instant at, Option<Precondition> when) {
        return when.Match(
            None: () => Refused(DataReason.Conflict),
            Some: rule => rule switch {
                Precondition.Absent => Refused(DataReason.Taken),
                Precondition.Exists => Refused(DataReason.NotFound),
                Precondition.Matching => IO.liftAsync(env => Cells<TCell>(db, scope, at).AnyAsync(row => row.Key == key, env.Token))
                    .Bind(present => Refused(present ? DataReason.Conflict : DataReason.NotFound)),
                Precondition.AtVersion => Refused(DataReason.Unsupported),
            });

        IO<T> Refused(DataReason reason) => IO.fail<T>(Fault.Of(reason, (Scope: scope, Key: key, When: when)));
    }

    private static Fin<Option<Revision>> Pinned(Option<Precondition> when)
        => Precondition.Revisioned(when).Map(_ => when.Bind(static rule => rule is Precondition.Matching match ? Some(match.Revision) : None));

    private static Fin<Option<string>> Textual<TKey>(EncodedBytes content, TKey key)
        => Some(content.Bytes)
            .Filter(_ => content.Kind == CodecKind.Json)
            .Traverse(bytes => Try.lift(() => s_json.GetString(bytes.Span)).Run().MapFail(error => Fault.Of(DataReason.Invalid, (Key: key, content.Kind), inner: error)))
            .As();

    private static IQueryable<CellRow<TCell>> Cells<TCell>(DataConnection db, string scope, Instant at, Option<Revision> pinned = default, [CallerMemberName] string operation = "")
        => pinned.Fold(
            db.GetTable<CellRow<TCell>>().TagQuery(operation).Where(row => row.Scope == scope && (row.ExpiresAt == null || row.ExpiresAt > at)),
            static (rows, revision) => rows.Where(row => row.Revision == revision));

    private static IQueryable<CellRow<TCell>> Paged<TCell>(DataConnection db, string scope, Instant at, Page page, [CallerMemberName] string operation = "")
        => page.Limit.Fold(
            page.After
                .Fold(
                    page.Prefix.Fold(Cells<TCell>(db, scope, at, operation: operation), static (rows, prefix) => {
                        Seq<Rune> kept = toSeq(prefix.EnumerateRunes().Reverse().SkipWhile(static rune => rune.Value is 0x10FFFF).Reverse());
                        return kept.Last
                            .Map(last => string.Concat(kept.Init.Add(new Rune(last.Value is 0xD7FF ? 0xE000 : last.Value + 1)).Map(static rune => rune.ToString())))
                            .Fold(
                                rows.Where(row => string.CompareOrdinal(row.Key, prefix) >= 0),
                                static (bounded, upper) => bounded.Where(row => string.CompareOrdinal(row.Key, upper) < 0));
                    }),
                    static (rows, after) => rows.Where(row => string.CompareOrdinal(row.Key, after) > 0))
                .OrderBy(static row => row.Key)
                .AsQueryable(),
            static (rows, count) => rows.Take(count));

    // --- [ROWS]

    protected internal override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope) => SqlTables.Select(Mapping, where, order, limit).Bind(run => Session(SqlAccess.Read, (db, _) => run(db), scope: scope));

    protected internal override Fin<IO<IO<Seq<TResult>>>> QueryRows<TResult>(Func<IDataContext, IQueryable<TResult>> build, Option<Scope> scope) {
        Func<DataConnection, IO<Seq<TResult>>> run = SqlTables.Query(build);
        return Session(SqlAccess.Read, (db, _) => run(db), scope: scope);
    }

    protected internal override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => SqlTables.Write(Mapping, mode, rows, Dialect.Provider.SqlProviderFlags)
            .Bind(run => Session(SqlAccess.Write, (db, _) => run(db), Some(IsolationLevel.ReadCommitted), scope));

    protected internal override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => SqlTables.Update(Mapping, where, updates).Bind(run => Session(SqlAccess.Write, (db, _) => run(db), scope: scope));

    protected internal override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => SqlTables.Delete(Mapping, where).Bind(run => Session(SqlAccess.Write, (db, _) => run(db), scope: scope));

    // --- [QUEUES]

    protected internal override Fin<IO<IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<Dedupe> dedupe)
        => Session(SqlAccess.Write, (db, at) =>
            from id in IO.lift(() => WorkId.From(Guid.CreateVersion7(Instant.Max(at, NodaConstants.UnixEpoch).ToDateTimeOffset())))
            from held in Queued(
                db,
                at,
                new WorkRow(queue, id, partition, WorkStatus.Ready, priority, at + delay.IfNone(NodaTime.Duration.Zero), at, data.Kind, data.Bytes.ToArray(), maxAttempts) {
                    DedupeKey = dedupe.Map(static stated => stated.Key).ValueUnsafe(),
                    DedupeFor = dedupe.Bind(static stated => stated.For).ToNullable(),
                    HeldKey = dedupe.Map(static stated => stated.Key).ValueUnsafe(),
                })
            select new WriteOutcome<WorkId>(held.Id, Deduplicated: held.Id != id),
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
                    Items(db, queue).Where(token.Matches(id)).Where(row => row.Status == WorkStatus.Leased && row.VisibleAt > at),
                    action,
                    at)
                .Set(static row => row.HeartbeatAt, at)
                .UpdateWithOutputAsync(static (_, row) => row.CancelRequested)
                .ToArrayAsync(env.Token))
            from fenced in cancelled is []
                ? IO.liftAsync(env => Items(db, queue)
                    .Where(token.Matches(id))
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
                    where.After
                        .Fold(
                            where.StaleAfter
                                .Map(span => at - span)
                                .Fold(
                                    where.Status.Fold(
                                        where.Id.Fold(Items(db, queue), static (rows, id) => rows.Where(row => row.Id == id)),
                                        static (rows, status) => rows.Where(row => row.Status == status)),
                                    static (rows, silent) => rows.Where(row => row.HeartbeatAt <= silent)),
                            static (rows, after) => rows.Where(row => row.Id > after))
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

    private static IQueryable<WorkRow> Items(DataConnection db, string queue, [CallerMemberName] string operation = "")
        => db.GetTable<WorkRow>().TagQuery(operation).Where(row => row.Queue == queue);

    // --- [MAINTENANCE]

    protected IO<Seq<MaintenanceStep>> Cleared<TId>(DataConnection db, Instant at, MaintenanceMode mode, Retention retention) {
        return from values in Removed<CellRow<EncodedBytes>, TId>(db, mode, rows => rows.Where(row => row.ExpiresAt <= at))
               from work in retention.FinishedWork.Map(kept => at - kept).Traverse(Finished).As()
               select values + work.ToSeq().Flatten();

        IO<Seq<MaintenanceStep>> Finished(Instant before)
            => Removed<WorkRow, TId>(db, mode, rows => rows
                .Where(static row => row.Status != WorkStatus.Ready && row.Status != WorkStatus.Leased)
                .Where(row => row.UpdatedAt <= before && (row.HeldKey == null || row.DedupeFor == null || SqlFunctions.Passed(row.UpdatedAt, row.DedupeFor, at))));
    }

    private IO<Seq<MaintenanceStep>> Removed<TRow, TId>(DataConnection db, MaintenanceMode mode, Func<IQueryable<TRow>, IQueryable<TRow>> spent) where TRow : class {
        int batch = db.Options.BulkCopyOptions.MaxBatchSize is > 0 and var countLimit ? countLimit : 10_000;
        string rowId = Dialect.RowIdColumn;
        return (mode switch {
            MaintenanceMode.Inspect => IO.liftAsync(env => spent(db.GetTable<TRow>()).LongCountAsync(env.Token)),
            MaintenanceMode.Apply => +Monad.recur(0L, removed => IO
                .liftAsync(env => {
                    IQueryable<TId> taken = Dialect.Unlocked(spent(db.GetTable<TRow>()).Take(batch)).Select(row => Sql.TableField<TRow, TId>(row, rowId)).AsCte();
                    return db.GetTable<TRow>().TagQuery(nameof(Maintain)).Where(row => taken.Contains(Sql.TableField<TRow, TId>(row, rowId))).DeleteAsync(env.Token);
                })
                .Map(count => count < batch ? Next.Done<long, long>(removed + count) : Next.Loop<long, long>(removed + count))),
        })
            .Map(count => Emptied(db.MappingSchema.GetEntityDescriptor(typeof(TRow)).Name.ToString(), count));
    }

    protected static Seq<MaintenanceStep> Emptied(string subject, long count) => count is 0 ? [] : Seq<MaintenanceStep>(new MaintenanceStep.Removed(subject, count));

    // --- [SEARCH]

    protected Fin<IO<IO<Seq<Hit<TRow>>>>> Searched<TRow, TId>(SearchMode mode, int limit, string rowId, Seq<ColumnDescriptor> fields,
        Func<Seq<(string Text, bool IsPhrase, bool IsExcluded)>, int, Fin<Func<DataConnection, IO<Seq<(TId Row, double Score)>>>>> lexical,
        Func<ReadOnlyMemory<float>, int, Fin<Func<DataConnection, IO<Seq<(TId Row, double Score)>>>>> nearest) where TRow : class where TId : notnull {
        int depth = mode is SearchMode.Hybrid ? int.CreateSaturating(limit * 4L) : limit;
        Option<Seq<(string Text, bool IsPhrase, bool IsExcluded)>> words = mode.Words.Map(static query => query.Lexemes.Strict());
        Option<Func<string, Seq<System.Range>>> highlight = words.Map(SearchQuery.Highlighter);
        Func<DataConnection, IO<Seq<(TId Row, double Score)>>> unasked = static _ => IO.pure(Seq<(TId Row, double Score)>());
        return from sides in (words.Traverse(terms => lexical(terms, depth)).As(), mode.Nearest.Traverse(embedding => nearest(embedding, depth)).As())
                   .Apply((worded, embedded) => (Worded: worded.IfNone(unasked), Embedded: embedded.IfNone(unasked)))
                   .As()
               from plan in Session(
                   SqlAccess.Read,
                   (db, _) => from matches in sides.Worded(db)
                              from vectors in sides.Embedded(db)
                              from hits in Read<TRow, TId>(db, highlight, rowId, fields, mode.Ranked(matches, vectors, limit))
                              select hits,
                   Some(IsolationLevel.RepeatableRead))
               select plan;
    }

    private static IO<Seq<Hit<TRow>>> Read<TRow, TId>(DataConnection db, Option<Func<string, Seq<System.Range>>> highlight, string rowId, Seq<ColumnDescriptor> fields,
        Seq<(TId Row, double Score)> ranked) where TRow : class where TId : notnull
        => ranked.IsEmpty
            ? IO.pure(Seq<Hit<TRow>>())
            : IO
                .liftAsync(env => {
                    IEnumerable<TId> ids = ranked.Map(static hit => hit.Row).AsEnumerable();
                    return db.GetTable<TRow>()
                        .TagQuery(nameof(QueryIndex))
                        .Where(row => ids.Contains(Sql.TableField<TRow, TId>(row, rowId)))
                        .Select(row => new { Id = Sql.TableField<TRow, TId>(row, rowId), Row = row })
                        .ToArrayAsync(env.Token);
                })
                .Map(found => toSeq(ranked.Join(
                        found,
                        static hit => hit.Row,
                        static row => row.Id,
                        (hit, row) => new Hit<TRow>(
                            row.Row,
                            hit.Score,
                            highlight.ToSeq().Bind(spans => fields.Map(field => (
                                Field: field.MemberName,
                                Spans: Optional(field.GetProviderValue(row.Row) as string).ToSeq().Bind(spans)))))))
                    .Strict());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class SqlFunctions {
    [Sql.Expression(ProviderName.PostgreSQL, "coalesce(octet_length({0}::text), octet_length({1}))::bigint", ServerSideOnly = true)]
    [Sql.Expression(ProviderName.SQLite, "octet_length(coalesce({0}, {1}))", ServerSideOnly = true)]
    internal static long ByteCount(string? json, byte[]? bytes) => throw new ServerSideOnlyException(nameof(ByteCount));

    [Sql.Expression(ProviderName.PostgreSQL, "{0} + {1} <= {2}", ServerSideOnly = true, IsPredicate = true)]
    [Sql.Expression(ProviderName.SQLite, "{0} + {1} / 100 <= {2}", ServerSideOnly = true, IsPredicate = true)]
    internal static bool Passed(Instant from, NodaTime.Duration? span, Instant at) => throw new ServerSideOnlyException(nameof(Passed));
}
