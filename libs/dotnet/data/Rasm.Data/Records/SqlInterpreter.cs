using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using System.Text;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Internal.SqlProvider;
using LinqToDB.Linq;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Data.Documents;
using Rasm.Traversals;

namespace Rasm.Data.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SqlAccess {
    Read,
    Write,
    Direct,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record CellRow<TCell>(string Scope, string Key, long Revision, int? SchemaVersion, CodecKind Codec, string? Json, byte[]? Bytes, Instant UpdatedAt, Instant? ExpiresAt) {
    internal EncodedBytes Content => new(Codec, Json is { } json ? Encoding.UTF8.GetBytes(json) : Bytes ?? []);
}

internal sealed record WorkRow(string Queue, WorkId Id, string Partition, WorkStatus Status, int Priority, Instant VisibleAt, Instant UpdatedAt, CodecKind DataCodec, byte[] Data,
    int MaxAttempts, int Attempts = 0, long Fence = 0, Guid? Token = null, string? OwnerHost = null, int? OwnerProcess = null, Instant? OwnerStart = null, Instant? HeartbeatAt = null,
    CodecKind? CheckpointCodec = null, byte[]? Checkpoint = null, bool CancelRequested = false, string? Detail = null, string? DedupeKey = null, NodaTime.Duration? DedupeFor = null,
    string? HeldKey = null) {
    internal Option<EncodedBytes> Resume => (Checkpoint, CheckpointCodec) is ( { } bytes, { } codec) ? new EncodedBytes(codec, bytes) : None;

    internal Option<WorkerId> Owner
        => (Status, OwnerHost, OwnerProcess, OwnerStart) is (WorkStatus.Leased, { } host, { } process, { } start) ? new WorkerId(host, process, start) : None;

    internal bool Holds(Instant at) => Status is WorkStatus.Ready or WorkStatus.Leased || UpdatedAt + (DedupeFor ?? NodaTime.Duration.Zero) > at;
}

public sealed class Upsert<TRow>(DataConnection db, params Seq<string> members) where TRow : class {
    private const int MaxParameters = short.MaxValue - 1;

    private readonly ISqlBuilder _names = db.DataProvider.CreateSqlBuilder(db.MappingSchema, db.Options);
    private readonly EntityDescriptor _entity = db.MappingSchema.GetEntityDescriptor(typeof(TRow));

    public string Overwriting
        => $"DO UPDATE SET {string.Join(", ", toSeq(_entity.Columns)
            .Filter(column => column is { SkipOnInsert: false, SkipOnUpdate: false } && !Keys.Exists(key => ReferenceEquals(key, column)))
            .Map(column => $"{Quoted(column.ColumnName)} = EXCLUDED.{Quoted(column.ColumnName)}"))}";

    private Seq<ColumnDescriptor> Keys
        => members.IsEmpty
            ? _entity.PrimaryKey
            : toSeq(_entity.Columns).Filter(column => members.Exists(member => string.Equals(member, column.MemberName, StringComparison.Ordinal))).Strict();

    public string Quoted(string column) => _names.ConvertInline(column, ConvertType.NameToQueryField);

    public Seq<(string Sql, DataParameter[] Cells)> Into(Seq<TRow> rows, string conflict, [CallerMemberName] string operation = "") {
        (Seq<ColumnDescriptor> keys, Seq<ColumnDescriptor> columns) = (Keys, toSeq(_entity.Columns).Filter(static column => !column.SkipOnInsert).Strict());
        return toSeq(rows.Rev().DistinctBy(row => keys.Map(key => key.GetProviderValue(row)).Strict()).Reverse().Chunk(MaxParameters / columns.Count)).Map(chunk => (
            Sql: $"""
                /* {operation} */
                INSERT INTO {_names.BuildObjectName(new StringBuilder(), _entity.Name)} AS stored ({Listed(columns)})
                VALUES {string.Join(", ", chunk.Select((_, row) => $"({string.Join(", ", columns.Map((_, column) => $"@{Parameter(row, column)}"))})"))}
                ON CONFLICT ({Listed(keys)}) {conflict}
                """,
            Cells: (DataParameter[])[.. chunk.SelectMany((held, row) => columns.Map((column, at) => new DataParameter(
                Parameter(row, at),
                column.GetProviderValue(held),
                column.GetDbDataType(completeDataType: true))))]));
    }

    private static string Parameter(int row, int column) => string.Create(CultureInfo.InvariantCulture, $"p{row}_{column}");

    private string Listed(Seq<ColumnDescriptor> columns) => string.Join(", ", columns.Map(column => Quoted(column.ColumnName)));
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class SqlInterpreter(IO<Instant> now, IAsyncDisposable resources, Option<(DataConnection Db, Scope Scope)> ambient) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    public override async ValueTask DisposeAsync() {
        await resources.DisposeAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
        GC.SuppressFinalize(this);
    }

    // --- [ENGINE]

    protected abstract IO<T> Opened<T>(SqlAccess access, Option<IsolationLevel> isolation, Func<DataConnection, IO<T>> body);

    protected abstract StoreInterpreter Joined(IO<Instant> now, DataConnection db, Scope scope);

    protected abstract Option<(DataReason Reason, object Subject)> Classified(Exception thrown);

    protected virtual Error Faulted(Error error)
        => error.Is(Errors.TimedOut)
            ? Fault.Of(DataReason.Unavailable, GetType(), inner: error)
            : error.Exception.Bind(Found).Map<Error>(found => Fault.Of(found.Reason, found.Subject, inner: error)).IfNone(error);

    private Option<(DataReason Reason, object Subject)> Found(Exception thrown)
        => Classified(thrown)
            || thrown switch {
                LinqToDB.Common.LinqToDBConvertException => Some((Reason: DataReason.Corrupt, Subject: (object)thrown.GetType())),
                LinqToDBException => Some((Reason: DataReason.Invalid, Subject: (object)thrown.GetType())),
                _ => Option<(DataReason Reason, object Subject)>.None,
            }
            || Optional(thrown.InnerException).Bind(Found);

    protected virtual IQueryable<TRow> Unlocked<TRow>(IQueryable<TRow> rows) where TRow : class => rows;

    protected virtual string Kept(string column) => $"DO UPDATE SET {column} = EXCLUDED.{column}";

    // --- [SESSIONS]

    public Fin<IO<IO<T>>> Session<T>(SqlAccess access, Func<DataConnection, Instant, IO<T>> body, Option<IsolationLevel> isolation = default, Option<Scope> scope = default)
        => Fault
            .Unless(
                (ambient.Map(static held => held.Scope) || scope)
                    .ForAll(held => (access, held) is (SqlAccess.Read, Scope.ReadTransaction or Scope.WriteTransaction) or (SqlAccess.Write, Scope.WriteTransaction)),
                DataReason.Unsupported,
                (Engine: GetType(), Access: access, Scope: ambient.Map(static held => held.Scope) || scope))
            .Map(_ => ambient
                .Match(
                    Some: held => Now.Bind(at => body(held.Db, at)),
                    None: () => Opened(access, isolation, db => Now.Bind(at => body(db, at))))
                .MapFail(Faulted)
                .Staged());

    protected internal override Fin<Unit> Accepts(Scope scope) => Entered(scope).Map(static _ => unit);

    protected internal override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => IO.lift(Entered(scope))
            .Bind(entered => Opened(
                entered.Access,
                Some(entered.Isolation),
                db => Now.Bind(at => IO.lift(() => plan(Joined(IO.pure(at), db, scope))).Flatten().Flatten())))
            .MapFail(Faulted);

    internal override Fin<IO<IO<T>>> Connected<T>(SqlAccess access, Option<IsolationLevel> isolation, Option<Scope> scope, Func<DataConnection, IO<T>> body)
        => Session(access, (db, _) => body(db), isolation, scope);

    private Fin<(SqlAccess Access, IsolationLevel Isolation)> Entered(Scope scope)
        => scope switch {
            Scope.ReadTransaction { Isolation: var isolation } => (SqlAccess.Read, isolation),
            Scope.WriteTransaction { Isolation: var isolation } => (SqlAccess.Write, isolation),
            Scope.Batch => Fault.Of(DataReason.Unsupported, (Engine: GetType(), Scope: scope)),
        };

    // --- [SCHEMA]

    public static StoreSchema Owned(StoreSchema schema, string prefix = "", Option<string> database = default)
        => schema
            .Entity(Celled<Stored<EncodedBytes>>($"{prefix}documents", database), Noticed(database, static (CellRow<Stored<EncodedBytes>> row) => row.Scope))
            .Entity(Celled<EncodedBytes>($"{prefix}values", database), Noticed(database, static (CellRow<EncodedBytes> row) => row.Scope))
            .Entity(
                map => map
                    .HasAttribute(Named($"{prefix}work", database))
                    .HasPrimaryKey(static row => row.Queue, 0)
                    .HasPrimaryKey(static row => row.Id, 1),
                [
                    new SchemaSpec<WorkRow>.Index(
                        $"{prefix}work_held",
                        IndexKind.Unique,
                        [ColumnRef.Of(static (WorkRow row) => row.Queue), ColumnRef.Of(static (WorkRow row) => row.Partition), ColumnRef.Of(static (WorkRow row) => row.HeldKey)]),
                    new SchemaSpec<WorkRow>.Index(
                        $"{prefix}work_live",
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
                    new SchemaSpec<WorkRow>.Check($"{prefix}work_status", Filter.In(static (WorkRow row) => row.Status, toSeq(Enum.GetValues<WorkStatus>()))),
                    new SchemaSpec<WorkRow>.Traffic(Workload.Hot),
                    .. Noticed(database, static row => row.Queue, ColumnRef.Of(static (WorkRow row) => row.Status)),
                ]);

    private static Seq<SchemaSpec<TRow>> Noticed<TRow>(Option<string> database, Expression<Func<TRow, string>> channel, params Seq<ColumnRef<TRow>> of) where TRow : class
        => database.ToSeq().Map<SchemaSpec<TRow>>(_ => new SchemaSpec<TRow>.Notices(ColumnRef.Of(channel), of));

    private static TableAttribute Named(string table, Option<string> database) => new(table) { Schema = database.ValueUnsafe(), IsColumnAttributeRequired = false };

    private static Action<EntityMappingBuilder<CellRow<TCell>>> Celled<TCell>(string table, Option<string> database)
        => map => map
            .HasAttribute(Named(table, database))
            .HasPrimaryKey(static row => row.Scope, 0)
            .HasPrimaryKey(static row => row.Key, 1)
            .Property(static row => row.Revision).HasSkipOnUpdate()
            .Property(static row => row.Json).HasDataType(DataType.Json);

    // --- [DOCUMENTS]

    protected internal override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => Got<Stored<EncodedBytes>, Stored<EncodedBytes>>(
            collection,
            key,
            static (row, content) => new Stored<EncodedBytes>(row.Key, content, Revision.Of(row.Revision), row.UpdatedAt, content.Bytes.Length, Optional(row.SchemaVersion)));

    protected internal override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Put<Stored<EncodedBytes>>(collection, key, content, version, None, when, static _ => 1);

    protected internal override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when) => Drop<Stored<EncodedBytes>>(collection, key, when);

    protected internal override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page)
        => Session(SqlAccess.Read, (db, at) => IO
            .liftAsync(env => Paged<Stored<EncodedBytes>>(db, collection, at, page)
                .Select(static row => new { row.Key, row.Revision, row.UpdatedAt, row.SchemaVersion, ByteCount = SqlFunctions.ByteCount(row.Json, row.Bytes) })
                .ToArrayAsync(env.Token))
            .Map(static rows => toSeq(rows).Map(static row => new Stored<Unit>(row.Key, unit, Revision.Of(row.Revision), row.UpdatedAt, row.ByteCount, Optional(row.SchemaVersion)))));

    // --- [VALUES]

    protected internal override Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key)
        => Got<EncodedBytes, (EncodedBytes Value, Revision Revision)>(keyspace, key, static (row, content) => (content, Revision.Of(row.Revision)));

    protected internal override Fin<IO<IO<Revision>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Put<EncodedBytes>(keyspace, key, value, None, expiry, when, static at => at.ToUnixTimeTicks());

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

    private Fin<IO<IO<Revision>>> Put<TCell>(string scope, string key, EncodedBytes content, Option<int> version, Option<NodaTime.Duration> expiry, Option<Precondition> when,
        Func<Instant, long> first)
        => (Pinned(when, (scope, key)), Textual(content, (scope, key)))
            .Apply(static (pinned, json) => (pinned, json))
            .As()
            .Bind(stated => Session(SqlAccess.Write, (db, at) =>
                from revisions in Stored(db, new CellRow<TCell>(
                    scope,
                    key,
                    first(at),
                    version.ToNullable(),
                    content.Kind,
                    stated.json.ValueUnsafe(),
                    stated.json.IsSome ? null : content.Bytes.ToArray(),
                    at,
                    expiry.Map(span => at + span).ToNullable()), when, stated.pinned)
                from revision in revisions.Head.Match(Some: IO.pure, None: () => Unmet<TCell, long>(db, scope, key, at, when))
                select Revision.Of(revision)));

    private static IO<Seq<long>> Stored<TCell>(DataConnection db, CellRow<TCell> row, Option<Precondition> when, Option<long> pinned)
        => when.ForAll(static stated => stated is Precondition.Absent)
            ? Overwritten(db, row, when.IsSome)
            : IO.liftVAsync(env => Cells<TCell>(db, row.Scope, row.UpdatedAt, pinned, nameof(Put))
                    .Where(stored => stored.Key == row.Key)
                    .Set(static stored => stored.Revision, static stored => stored.Revision + 1)
                    .Set(static stored => stored.SchemaVersion, row.SchemaVersion)
                    .Set(static stored => stored.Codec, row.Codec)
                    .Set(static stored => stored.Json, row.Json)
                    .Set(static stored => stored.Bytes, row.Bytes)
                    .Set(static stored => stored.UpdatedAt, row.UpdatedAt)
                    .Set(static stored => stored.ExpiresAt, row.ExpiresAt)
                    .UpdateWithOutputAsync(static (_, stored) => stored.Revision)
                    .ToArrayAsync(env.Token))
                .Map(static revisions => toSeq(revisions));

    private static IO<Seq<long>> Overwritten<TCell>(DataConnection db, CellRow<TCell> row, bool expired) {
        Upsert<CellRow<TCell>> cells = new(db);
        (string revision, string expiry, string written) = (cells.Quoted(nameof(row.Revision)), cells.Quoted(nameof(row.ExpiresAt)), cells.Quoted(nameof(row.UpdatedAt)));
        return Returned<CellRow<TCell>, long>(
            db,
            cells,
            row,
            $"{cells.Overwriting}, {revision} = stored.{revision} + 1 {(expired ? $"WHERE stored.{expiry} <= EXCLUDED.{written}" : "")} RETURNING {revision}",
            nameof(Put));
    }

    private Fin<IO<IO<bool>>> Drop<TCell>(string scope, string key, Option<Precondition> when)
        => Pinned(when, (scope, key))
            .Bind(pinned => Session(SqlAccess.Write, (db, at) => IO
                .liftAsync(env => Cells<TCell>(db, scope, at, pinned).Where(row => row.Key == key).DeleteAsync(env.Token))
                .Bind(count => count is 0 && when.IsSome ? Unmet<TCell, bool>(db, scope, key, at, when) : IO.pure(count > 0))));

    private static IO<T> Unmet<TCell, T>(DataConnection db, string scope, string key, Instant at, Option<Precondition> when)
        => IO.liftAsync(env => Cells<TCell>(db, scope, at).AnyAsync(row => row.Key == key, env.Token))
            .Bind(present => IO.fail<T>(Fault.Of(
                (present, when.Exists(static stated => stated is Precondition.Absent)) switch {
                    (_, true) => DataReason.Taken,
                    (true, false) => DataReason.Conflict,
                    (false, false) => DataReason.NotFound,
                },
                (Scope: scope, Key: key, When: when))));

    private static Fin<Option<long>> Pinned<TKey>(Option<Precondition> when, TKey key)
        => when
            .Bind(static stated => stated switch {
                Precondition.Matching { Revision: var revision } => Some(revision.Version),
                Precondition.AtVersion { Version: var version } => Some(Some(version)),
                Precondition.Absent or Precondition.Exists => Option<Option<long>>.None,
            })
            .Traverse(pinned => pinned.ToFin(Fault.Of(DataReason.Invalid, (Key: key, When: when))))
            .As();

    private static Fin<Option<string>> Textual<TKey>(EncodedBytes content, TKey key)
        => Some(content.Bytes)
            .Filter(_ => content.Kind == CodecKind.Json)
            .Traverse(bytes => Try.lift(() => s_json.GetString(bytes.Span)).Run().MapFail(error => Fault.Of(DataReason.Invalid, (Key: key, content.Kind), inner: error)))
            .As();

    private static IQueryable<CellRow<TCell>> Cells<TCell>(DataConnection db, string scope, Instant at, Option<long> pinned = default, [CallerMemberName] string operation = "")
        => pinned.Fold(
            db.GetTable<CellRow<TCell>>().TagQuery(operation).Where(row => row.Scope == scope && (row.ExpiresAt == null || row.ExpiresAt > at)),
            static (rows, revision) => rows.Where(row => row.Revision == revision));

    private static IQueryable<CellRow<TCell>> Paged<TCell>(DataConnection db, string scope, Instant at, Page page, [CallerMemberName] string operation = "")
        => page.Limit.Fold(
            page.After
                .Fold(
                    page.Prefix.Fold(Cells<TCell>(db, scope, at, operation: operation), static (rows, prefix) => rows.Where(row => SqlFunctions.Prefixed(row.Key, prefix))),
                    static (rows, after) => rows.Where(row => string.CompareOrdinal(row.Key, after) > 0))
                .OrderBy(static row => row.Key)
                .AsQueryable(),
            static (rows, count) => rows.Take(count));

    private static readonly UTF8Encoding s_json = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    // --- [ROWS]

    protected internal override IO<long> Written<TRow>(DataConnection db, WriteMode mode, Seq<TRow> rows)
        => mode is WriteMode.Upsert ? Upserted(db, new Upsert<TRow>(db), rows) : base.Written(db, mode, rows);

    private static IO<long> Upserted<TRow>(DataConnection db, Upsert<TRow> upsert, Seq<TRow> rows) where TRow : class
        => upsert
            .Into(rows, upsert.Overwriting, nameof(WriteRows))
            .MapM(statement => Statement(typeof(TRow), token => db.ExecuteAsync(statement.Sql, token, statement.Cells)))
            .Map(static counts => counts.Sum(static count => (long)count));

    private static IO<Seq<T>> Returned<TRow, T>(DataConnection db, Upsert<TRow> upsert, TRow row, string conflict, string operation) where TRow : class
        => upsert
            .Into(Seq(row), conflict, operation)
            .MapM(statement => IO.liftAsync(env => db.QueryToArrayAsync<T>(statement.Sql, env.Token, statement.Cells)))
            .Map(static found => found.Bind(static held => toSeq(held)));

    // --- [QUEUES]

    protected internal override Fin<IO<IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<Dedupe> dedupe)
        => Session(SqlAccess.Write, (db, at) =>
            from id in IO.lift(() => WorkId.From(Guid.CreateVersion7(at.ToDateTimeOffset())))
            from held in Queued(db, at, new WorkRow(queue, id, partition, WorkStatus.Ready, priority, at + delay.IfNone(NodaTime.Duration.Zero), at, data.Kind, data.Bytes.ToArray(), maxAttempts) {
                DedupeKey = dedupe.Map(static stated => stated.Key).ValueUnsafe(),
                DedupeFor = dedupe.Bind(static stated => stated.For).ToNullable(),
                HeldKey = dedupe.Map(static stated => stated.Key).ValueUnsafe(),
            })
            select new WriteOutcome<WorkId>(held.Id, Deduplicated: held.Id != id));

    protected internal override Fin<IO<IO<Seq<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count, Option<string> partition)
        => Session(SqlAccess.Write, (db, at) =>
            from token in IO.lift(Guid () => Guid.CreateVersion7(at.ToDateTimeOffset()))
            let due = partition.Fold(
                Items(db, queue).Where(row => row.VisibleAt <= at),
                static (rows, stated) => rows.Where(row => row.Partition == stated))
            from lapsed in IO.liftAsync(env => Reopened(Claimed(db, queue, due.Where(static row => row.Status == WorkStatus.Leased)), at).UpdateAsync(env.Token))
            let next = due
                .Where(static row => row.Status == WorkStatus.Ready)
                .OrderByDescending(static row => row.Priority)
                .ThenBy(static row => row.VisibleAt)
                .ThenBy(static row => row.Id)
                .Take(count)
            from leased in IO.liftVAsync(env => Claimed(db, queue, next)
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
            select toSeq(leased.OrderByDescending(static row => row.Priority).ThenBy(static row => row.Id)).Map(row => new Lease<EncodedBytes, EncodedBytes>(
                row.Queue,
                row.Id,
                row.Partition,
                new DeliveryToken(row.Fence, token),
                new EncodedBytes(row.DataCodec, row.Data),
                row.Resume,
                row.Attempts,
                row.VisibleAt)));

    protected internal override Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => Session(SqlAccess.Write, (db, at) =>
            from cancelled in IO.liftVAsync(env => Advanced(
                    Items(db, queue)
                        .Where(row => row.Id == id && row.Status == WorkStatus.Leased && row.Fence == token.Fence && row.Token == token.Token)
                        .Where(row => row.CancelRequested || row.VisibleAt > at),
                    action,
                    at)
                .Set(static row => row.HeartbeatAt, at)
                .UpdateWithOutputAsync(static (_, row) => row.CancelRequested)
                .ToArrayAsync(env.Token))
            from fenced in cancelled is []
                ? IO.liftAsync(env => Items(db, queue).Where(row => row.Id == id && row.Fence == token.Fence).Select(static row => row.Status).ToArrayAsync(env.Token))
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
        Upsert<WorkRow> work = new(db, nameof(row.Queue), nameof(row.Partition), nameof(row.HeldKey));
        Seq<string> returned = Seq(nameof(row.Id), nameof(row.Status), nameof(row.UpdatedAt), nameof(row.DedupeFor)).Map(work.Quoted);
        return Returned<WorkRow, WorkRow>(db, work, row, $"{Kept(work.Quoted(nameof(row.HeldKey)))} RETURNING {string.Join(", ", returned)}", nameof(Enqueue))
            .Map(static stored => stored[0])
            .Bind(held => held.Id == row.Id || held.Holds(at)
                ? IO.pure(held)
                : IO.liftAsync(env => Items(db, row.Queue, nameof(Enqueue))
                        .Where(spent => spent.Id == held.Id && spent.UpdatedAt == held.UpdatedAt)
                        .Set(static spent => spent.HeldKey, default(string))
                        .UpdateAsync(env.Token))
                    .Bind(_ => Queued(db, at, row)));
    }

    private IQueryable<WorkRow> Claimed(DataConnection db, string queue, IQueryable<WorkRow> rows) {
        IQueryable<WorkId> free = Unlocked(rows).Select(static row => row.Id).AsCte();
        return Items(db, queue, nameof(Lease)).Where(row => free.Contains(row.Id));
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

    private const int Batch = 10_000;

    protected IO<Seq<MaintenanceStep>> Cleared<TId>(DataConnection db, Instant at, string rowId, MaintenanceMode mode, Retention retention)
        => from values in Removed<CellRow<EncodedBytes>, TId>(db, rowId, mode, rows => rows.Where(row => row.ExpiresAt <= at))
           from work in retention.FinishedWork
               .Map(kept => at - kept)
               .Traverse(before => Removed<WorkRow, TId>(db, rowId, mode, rows => rows
                   .Where(static row => row.Status != WorkStatus.Ready && row.Status != WorkStatus.Leased)
                   .Where(row => row.UpdatedAt <= before && (row.HeldKey == null || row.DedupeFor == null || SqlFunctions.Passed(row.UpdatedAt, row.DedupeFor, at)))))
               .As()
           select values + work.ToSeq().Flatten();

    private IO<Seq<MaintenanceStep>> Removed<TRow, TId>(DataConnection db, string rowId, MaintenanceMode mode, Func<IQueryable<TRow>, IQueryable<TRow>> spent) where TRow : class
        => (mode switch {
            MaintenanceMode.Inspect => IO.liftAsync(env => spent(db.GetTable<TRow>()).LongCountAsync(env.Token)),
            MaintenanceMode.Apply => +Monad.recur(0L, removed => IO
                .liftAsync(env => {
                    IQueryable<TId> taken = Unlocked(spent(db.GetTable<TRow>()).Take(Batch)).Select(row => Sql.TableField<TRow, TId>(row, rowId)).AsCte();
                    return db.GetTable<TRow>().TagQuery(nameof(Maintain)).Where(row => taken.Contains(Sql.TableField<TRow, TId>(row, rowId))).DeleteAsync(env.Token);
                })
                .Map(count => count < Batch ? Next.Done<long, long>(removed + count) : Next.Loop<long, long>(removed + count))),
        })
            .Map(count => Emptied(db.MappingSchema.GetEntityDescriptor(typeof(TRow)).Name.ToString(), count));

    protected static Seq<MaintenanceStep> Emptied(string subject, long count) => count is 0 ? [] : Seq<MaintenanceStep>(new MaintenanceStep.Removed(subject, count));

    // --- [SEARCH]

    protected Fin<IO<IO<Seq<Hit<TRow>>>>> Searched<TRow, TId>(SearchMode mode, int limit, string rowId, Seq<ColumnDescriptor> fields,
        Func<Seq<(string Text, bool IsPhrase, bool IsExcluded)>, int, Fin<Func<DataConnection, IO<Seq<(TId Row, double Score)>>>>> lexical,
        Func<ReadOnlyMemory<float>, int, Fin<Func<DataConnection, IO<Seq<(TId Row, double Score)>>>>> nearest) where TRow : class where TId : notnull {
        int depth = int.CreateSaturating(limit * 4L);
        Func<DataConnection, IO<Seq<(TId Row, double Score)>>> unasked = static _ => IO.pure(Seq<(TId Row, double Score)>());
        return (mode.Words.Traverse(query => lexical(query.Lexemes, depth)).As(), mode.Nearest.Traverse(embedding => nearest(embedding, depth)).As())
            .Apply((worded, embedded) => (Worded: worded.IfNone(unasked), Embedded: embedded.IfNone(unasked)))
            .As()
            .Bind(sides => Session(
                SqlAccess.Read,
                (db, _) => from words in sides.Worded(db)
                           from vectors in sides.Embedded(db)
                           from hits in Read<TRow, TId>(db, mode, rowId, fields, mode.Ranked(words, vectors, limit))
                           select hits,
                Some(IsolationLevel.RepeatableRead)));
    }

    private static IO<Seq<Hit<TRow>>> Read<TRow, TId>(DataConnection db, SearchMode mode, string rowId, Seq<ColumnDescriptor> fields, Seq<(TId Row, double Score)> ranked)
        where TRow : class where TId : notnull {
        IEnumerable<TId> ids = ranked.Map(static hit => hit.Row).AsEnumerable();
        return IO
            .liftAsync(env => db.GetTable<TRow>()
                .TagQuery(nameof(QueryIndex))
                .Where(row => ids.Contains(Sql.TableField<TRow, TId>(row, rowId)))
                .Select(row => new { Id = Sql.TableField<TRow, TId>(row, rowId), Row = row })
                .ToArrayAsync(env.Token))
            .Map(found => toSeq(ranked.Join(
                    found,
                    static hit => hit.Row,
                    static row => row.Id,
                    (hit, row) => new Hit<TRow>(row.Row, hit.Score, mode.Words.ToSeq().Bind(query => Highlights(query, fields, row.Row)))))
                .Strict());
    }

    private static Seq<(string Field, Seq<System.Range> Spans)> Highlights<TRow>(SearchQuery query, Seq<ColumnDescriptor> fields, TRow row) where TRow : class
        => fields.Map(field => (Field: field.MemberName, Spans: Optional(field.GetProviderValue(row) as string).ToSeq().Bind(query.Highlight)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class SqlFunctions {
    [Sql.Expression(ProviderName.PostgreSQL, "{0} ^@ {1}", ServerSideOnly = true, IsPredicate = true)]
    [Sql.Expression(ProviderName.SQLite, "({0} >= {1} AND {0} < {1} || char(1114111))", ServerSideOnly = true, IsPredicate = true)]
    internal static bool Prefixed(string key, string prefix) => throw new ServerSideOnlyException(nameof(Prefixed));

    [Sql.Expression(ProviderName.PostgreSQL, "coalesce(octet_length({0}::text), octet_length({1}))::bigint", ServerSideOnly = true)]
    [Sql.Expression(ProviderName.SQLite, "octet_length(coalesce({0}, {1}))", ServerSideOnly = true)]
    internal static long ByteCount(string? json, byte[]? bytes) => throw new ServerSideOnlyException(nameof(ByteCount));

    [Sql.Expression(ProviderName.PostgreSQL, "{0} + {1} <= {2}", ServerSideOnly = true, IsPredicate = true)]
    [Sql.Expression(ProviderName.SQLite, "{0} + {1} / 100 <= {2}", ServerSideOnly = true, IsPredicate = true)]
    internal static bool Passed(Instant from, NodaTime.Duration? span, Instant at) => throw new ServerSideOnlyException(nameof(Passed));
}
