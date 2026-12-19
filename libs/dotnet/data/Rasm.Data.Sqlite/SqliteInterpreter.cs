using System.Data;
using System.Globalization;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.SQLite;
using LinqToDB.Mapping;
using Microsoft.Data.Sqlite;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Data.Sqlite;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record SqliteDatabase(SqliteAddress Address, SqlDialect Dialect, SqliteSchema Schema, JsonSerializerOptions Json, SqliteConnection Writer,
    string Reader, int BusyTimeoutMs) : IAsyncDisposable {
    internal Microsoft.VisualStudio.Threading.AsyncSemaphore WriterGate { get; } = new(1);

    internal Microsoft.VisualStudio.Threading.AsyncSemaphore ReaderGate { get; } = new(Address.MaxReaders);

    internal DataOptions Options { get; } = new DataOptions().UseMappingSchema(Schema.Mapping)
        .UseBulkCopyMaxParametersForBatch(raw.sqlite3_limit(Writer.Handle, raw.SQLITE_LIMIT_VARIABLE_NUMBER, -1));

    internal static Fin<sqlite3> Handle(SqliteConnection connection)
        => Optional(connection.Handle).Filter(static held => !held.IsClosed && !held.IsInvalid)
            .ToFin(Fault.Of(DataReason.Unavailable, typeof(SqliteConnection)));

    public ValueTask DisposeAsync()
        => new(SqliteInterpreter.OffUi(IO.liftAsync(env => WriterGate.EnterAsync(env.Token)).Using(
                _ => IO.liftVAsync(() => Writer.DisposeAsync().ToUnit()),
                static lease => IO.lift(lease.Dispose)))
            .Ensuring(IO.lift(WriterGate.Dispose))
            .Ensuring(IO.lift(ReaderGate.Dispose))
            .RunSafeAsync()
            .AsTask());
}

internal sealed class SqliteInterpreter(IO<Instant> now, SqliteDatabase database, Option<(DataConnection Db, Scope Scope)> ambient)
    : SqlInterpreter(now, database.Dialect, database, ambient) {
    private static readonly ConditionalWeakTable<StoreSchema, Lazy<Fin<SqliteSchema>>> s_schemas = [];
    private static readonly ConditionalWeakTable<sqlite3, string> s_extensions = [];
    private static readonly HashMap<int, DataReason> s_reasons = toHashMap(Seq<(DataReason Reason, Seq<int> Codes)>(
            (DataReason.Contended, [raw.SQLITE_BUSY, raw.SQLITE_LOCKED]),
            (DataReason.Unavailable, [raw.SQLITE_IOERR, raw.SQLITE_FULL, raw.SQLITE_CANTOPEN, raw.SQLITE_NOMEM, raw.SQLITE_PROTOCOL, raw.SQLITE_NOLFS]),
            (DataReason.Taken, [raw.SQLITE_CONSTRAINT_UNIQUE, raw.SQLITE_CONSTRAINT_PRIMARYKEY, raw.SQLITE_CONSTRAINT_ROWID]),
            (DataReason.Invalid, [raw.SQLITE_CONSTRAINT, raw.SQLITE_TOOBIG, raw.SQLITE_MISMATCH, raw.SQLITE_RANGE]),
            (DataReason.Corrupt, [raw.SQLITE_CORRUPT, raw.SQLITE_NOTADB]),
            (DataReason.AccessDenied, [raw.SQLITE_PERM, raw.SQLITE_READONLY, raw.SQLITE_AUTH]))
        .Bind(static row => row.Codes.Map(code => (code, row.Reason))));
    private static readonly SqlDialect s_dialect = new(
        SQLiteTools.GetDataProvider(SQLiteProvider.Microsoft),
        static error => error.Exception
            .Bind(Unwrapped)
            .Bind(sqlite => sqlite.SqliteErrorCode is raw.SQLITE_INTERRUPT
                ? Some(Errors.Cancelled)
                : (s_reasons.Find(sqlite.SqliteExtendedErrorCode) || s_reasons.Find(sqlite.SqliteErrorCode))
                    .Map<Error>(reason => Fault.Of(reason, typeof(SqliteInterpreter), inner: error)))
            .IfNone(error)) { TablePrefix = "_" };

    // --- [LIFECYCLE]

    private SqliteDatabase Database { get; } = database;

    protected override MappingSchema Mapping => Database.Schema.Mapping;

    protected override StoreCapabilities Capabilities => base.Capabilities | StoreCapabilities.Maintain | StoreCapabilities.Events | StoreCapabilities.Search;

    internal static IO<T> OffUi<T>(IO<T> work)
        => IO.liftVAsync(env => SynchronizationContext.Current is null
            ? work.RunAsync(env)
            : new ValueTask<T>(Task.Run(() => work.RunAsync(env).AsTask(), env.Token)));

    internal static IO<StoreInterpreter> Open(SqliteAddress address, IO<Instant> now, Option<string> vector)
        => OffUi(
            from schema in IO.lift(() => s_schemas.GetValue(address.Schema.IfNone(StoreSchema.Empty), declared => new Lazy<Fin<SqliteSchema>>(
                   () => SqliteSchema.Of(Owned(declared, s_dialect), s_dialect, vector))).Value)
            let baseBuilder = address.Path.Match(
                Some: static path => new SqliteConnectionStringBuilder { DataSource = path.To(), ForeignKeys = true },
                None: static () => new SqliteConnectionStringBuilder { DataSource = $"/{Guid.CreateVersion7():N}", Vfs = "memdb", ForeignKeys = true })
            let busyMs = address.BusyTimeout.Match(
                Some: static span => int.CreateSaturating(double.Ceiling(span.TotalMilliseconds)),
                None: () => baseBuilder.DefaultTimeout * 1000)
            let source = new SqliteConnectionStringBuilder(baseBuilder.ConnectionString) { DefaultTimeout = -1 }.ConnectionString
            let reader = new SqliteConnectionStringBuilder(source) { Mode = SqliteOpenMode.ReadOnly, Pooling = address.PoolReaders }.ConnectionString
            let writerSource = new SqliteConnectionStringBuilder(source) { Pooling = false }.ConnectionString
            let json = address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()))
            from opened in Connected(writerSource, schema.Vec0, busyMs).MapFail(s_dialect.MapFault).Transferring(writer =>
                IO.lift(() => new SqliteDatabase(address, s_dialect, schema, json, writer, reader, busyMs)).Transferring(database => {
                    SqliteInterpreter interpreter = new(now, database, None);
                    return interpreter.Opened(SqlAccess.Direct, None, interpreter.Prepared).MapFail(interpreter.Faulted).Map<StoreInterpreter>(_ => interpreter);
                }, static database => IO.lift(database.WriterGate.Dispose).Ensuring(IO.lift(database.ReaderGate.Dispose))))
            select opened);

    private IO<Unit> Prepared(DataConnection db)
        => from vacuum in db.Executed("PRAGMA auto_vacuum = INCREMENTAL;")
           from journal in when(Database.Address.Path.IsSome,
               from current in IO.lift(() => db.Execute<string>("PRAGMA journal_mode;"))
               from updated in string.Equals(current, "wal", StringComparison.OrdinalIgnoreCase)
                   ? IO.pure(current)
                   : IO.lift(() => db.Execute<string>("PRAGMA journal_mode = WAL;"))
               from enabled in guard<Error>(string.Equals(updated, "wal", StringComparison.OrdinalIgnoreCase),
                   () => Fault.Of(DataReason.Unavailable, (Expected: "wal", Actual: updated)))
               select unit).As()
           from synchronous in (Database.Address.Synchronous || Some(SqliteSynchronous.Normal).Filter(_ => Database.Address.Path.IsSome))
               .Traverse(level => db.Executed($"PRAGMA synchronous = {level};")).As()
           from checkpoint in Database.Address.WalAutoCheckpointPages
               .Traverse(pages => db.Executed(string.Create(CultureInfo.InvariantCulture, $"PRAGMA wal_autocheckpoint = {pages};"))).As()
           from optimized in db.Executed("PRAGMA optimize = 0x10002;").MapFail(Faulted)
               | @catch(DataReason.Contended.IsCauseOf, static _ => IO.pure(unit))
           from applied in Database.Schema.Reconcile(db, SchemaMode.ApplySafe).Map(static _ => unit)
               | @catch(DataReason.SchemaBlocked.IsCauseOf, static _ => IO.pure(unit))
           select unit;

    private static IO<SqliteConnection> Connected(string source, Option<string> vec0, int busyTimeoutMs)
        => IO.lift(() => new SqliteConnection(source)).Transferring(connection =>
            from opened in IO.lift(connection.Open)
            from handle in IO.lift(SqliteDatabase.Handle(connection))
            from timed in IO.lift(() => SqliteException.ThrowExceptionForRC(raw.sqlite3_busy_timeout(handle, busyTimeoutMs), handle))
            from extended in vec0.Traverse(module => IO.lift(() => s_extensions.GetValue(handle, _ => {
                connection.LoadExtension(module, "sqlite3_vec_init");
                return module;
            }))).As()
            select connection);

    // --- [SESSIONS]

    protected override StoreInterpreter Joined(IO<Instant> now, DataConnection db, Scope scope) => new SqliteInterpreter(now, Database, Some((db, scope)));

    protected override IO<T> Opened<T>(SqlAccess access, Option<IsolationLevel> isolation, Func<DataConnection, IO<T>> body)
        => OffUi(access switch {
            SqlAccess.Read => IO.liftAsync(env => Database.ReaderGate.EnterAsync(env.Token)).Using(
                _ => Connected(Database.Reader, Database.Schema.Vec0, Database.BusyTimeoutMs).Using(open => Transact(open, isolation, deferred: true, body)),
                static lease => IO.lift(lease.Dispose)),
            SqlAccess.Write or SqlAccess.Direct => IO.liftAsync(env => Database.WriterGate.EnterAsync(env.Token)).Using(
                _ => Transact(Database.Writer, isolation, deferred: false, body),
                static lease => IO.lift(lease.Dispose)),
        });

    private IO<T> Transact<T>(SqliteConnection open, Option<IsolationLevel> isolation, bool deferred, Func<DataConnection, IO<T>> body)
        => isolation.Match(
            Some: level => IO.lift(env => {
                using SqliteInterrupt interrupt = new(open, env.Token);
                return open.BeginTransaction(level, deferred);
            }).Using(transaction => Attached(open, Some(transaction), body)),
            None: () => Attached(open, None, body));

    private IO<T> Attached<T>(SqliteConnection open, Option<SqliteTransaction> transaction, Func<DataConnection, IO<T>> body)
        => IO.lift(() => new DataConnection(transaction.Map(held => Database.Options.UseTransaction(Dialect.Provider, held))
                .IfNone(() => Database.Options.UseConnection(Dialect.Provider, open, disposeConnection: false))))
            .Using(db => IO.env.Bind(env => IO.lift(() => new SqliteInterrupt(open, env.Token)).Using(
                _ => from value in body(db)
                     from committed in transaction.Traverse(static held => IO.lift(commitEnv => {
                         commitEnv.Token.ThrowIfCancellationRequested();
                         held.Commit();
                         return unit;
                     })).As()
                     select value,
                static interrupt => IO.lift(interrupt.Dispose))));

    private static Option<SqliteException> Unwrapped(Exception thrown)
        => thrown switch {
            SqliteException sqlite => Some(sqlite),
            _ => Optional(thrown.InnerException).Bind(Unwrapped),
        };

    // --- [SNAPSHOTS]

    internal Fin<IO<IO<Unit>>> Backup(FilePath destination, int pagesPerStep, Option<Scope> scope) {
        return (Fault.Unless(scope.IsNone && AmbientScope.IsNone, DataReason.Unsupported, (Operation: nameof(Backup), Scope: scope || AmbientScope)),
                Fault.Unless(pagesPerStep >= 1, DataReason.Invalid, (Operation: nameof(Backup), PagesPerStep: pagesPerStep)))
            .Apply(static (_, _) => unit)
            .As()
            .Bind(_ => Session(SqlAccess.Read, Snapshot));

        IO<Unit> Snapshot(DataConnection db, Instant _)
            => from live in Database.Address.Path.Traverse(static path => FilePublication.Identity(path, follow: true)).As()
               from target in FilePublication.Identity(destination, follow: true)
               from distinct in guard<Error>(!live.Exists(source => source.IsSome && source == target),
                   () => Fault.Of(DataReason.Invalid, (Operation: nameof(Backup), Destination: destination)))
               from sourceHandle in IO.lift(() => SqliteDatabase.Handle((SqliteConnection)db.OpenDbConnection()))
               from published in FilePublication.WritePath(
                   destination,
                   staged => CopyBackup(sourceHandle, staged, pagesPerStep, Database.BusyTimeoutMs))
               select published;
    }

    private static IO<Unit> CopyBackup(sqlite3 sourceHandle, FilePath staged, int pagesPerStep, int busyBudgetMs) {
        string destinationSource = new SqliteConnectionStringBuilder { DataSource = staged.To(), Mode = SqliteOpenMode.ReadWriteCreate, Pooling = false }.ConnectionString;
        return IO.lift(() => new SqliteConnection(destinationSource)).Using(destination =>
            from opened in IO.lift(destination.Open)
            from destHandle in IO.lift(SqliteDatabase.Handle(destination))
            from copied in IO.liftAsync(async env => {
                using sqlite3_backup backup = raw.sqlite3_backup_init(destHandle, "main", sourceHandle, "main");
                if (backup.IsInvalid)
                    SqliteException.ThrowExceptionForRC(raw.sqlite3_errcode(destHandle), destHandle);
                bool completed = false;
                try {
                    int waitedMs = 0;
                    while (true) {
                        env.Token.ThrowIfCancellationRequested();
                        int rc = raw.sqlite3_backup_step(backup, pagesPerStep);
                        if (rc is raw.SQLITE_DONE) {
                            completed = true;
                            break;
                        }

                        if (rc is raw.SQLITE_OK) {
                            waitedMs = 0;
                            continue;
                        }

                        if (rc is raw.SQLITE_BUSY or raw.SQLITE_LOCKED) {
                            if (busyBudgetMs <= 0 || waitedMs >= busyBudgetMs)
                                SqliteException.ThrowExceptionForRC(rc, destHandle);
                            int pause = int.Min(50, busyBudgetMs - waitedMs);
                            await Task.Delay(pause, env.Token).ConfigureAwait(false);
                            waitedMs += pause;
                            continue;
                        }

                        SqliteException.ThrowExceptionForRC(rc, destHandle);
                    }
                } finally {
                    int finishRc = raw.sqlite3_backup_finish(backup);
                    if (completed)
                        SqliteException.ThrowExceptionForRC(finishRc, destHandle);
                }

                return unit;
            })
            select copied);
    }

    internal Fin<IO<IO<(int LogPages, int CheckpointedPages)>>> Checkpoint(SqliteCheckpoint mode, Option<Scope> scope)
        => from valid in Fault.Unless(Enum.IsDefined(mode), DataReason.Invalid, (typeof(SqliteAddress), mode))
           from onDisk in Fault.Unless(Database.Address.Path.IsSome, DataReason.Unsupported, (typeof(SqliteAddress), mode))
           from plan in Session(SqlAccess.Direct, (_, _) => IO.lift(() => SqliteDatabase.Handle(Database.Writer)).Map(handle => {
               int code = raw.sqlite3_wal_checkpoint_v2(handle, Database.Writer.Database, (int)mode, out int log, out int moved);
               SqliteException.ThrowExceptionForRC(code, handle);
               return (LogPages: log, CheckpointedPages: moved);
           }), scope: scope)
           select plan;

    internal Fin<IO<IO<Unit>>> Optimize(Option<Scope> scope)
        => Session(SqlAccess.Direct, static (db, _) => db.Executed("PRAGMA optimize;"), scope: scope);

    // --- [BLOBS]

    internal Fin<IO<IO<TResult>>> ReadBlob<TRow, TResult>(ColumnRef<TRow> column, long rowId, Func<SqliteBlob, CancellationToken, ValueTask<TResult>> consume,
        Option<Scope> scope) where TRow : class
        => from table in Database.Schema.Table(typeof(TRow))
           from descriptor in table.BlobColumn(column, writable: false)
           let tableName = table.Descriptor.Name.Name
           let columnName = descriptor.ColumnName
           let probe = $"SELECT typeof({columnName.Quoted()}) FROM {tableName.Quoted()} WHERE {table.RowId.Quoted()} = @rowId"
           from plan in Session(SqlAccess.Read, (db, _) =>
               from cellType in IO.liftAsync(env => db.QueryToArrayAsync<string>(probe, env.Token, new DataParameter("rowId", rowId, DataType.Int64)))
               from found in guard<Error>(cellType.Length > 0, () => Fault.Of(DataReason.NotFound, (Table: tableName, Column: columnName, RowId: rowId)))
               from isBlob in guard<Error>(string.Equals(cellType[0], "blob", StringComparison.Ordinal),
                   () => Fault.Of(DataReason.Invalid, (Table: tableName, Column: columnName, RowId: rowId, Type: cellType[0])))
               from value in IO.lift(() => new SqliteBlob((SqliteConnection)db.OpenDbConnection(), tableName, columnName, rowId, readOnly: true))
                   .Using(blob => IO.liftVAsync(env => consume(blob, env.Token)))
               select value, Some(IsolationLevel.Serializable), scope)
           select plan;

    internal Fin<IO<IO<TResult>>> WriteBlob<TRow, TResult>(ColumnRef<TRow> column, long rowId, Func<SqliteBlob, CancellationToken, ValueTask<TResult>> write,
        Option<long> allocateBytes, Option<Scope> scope) where TRow : class
        => from table in Database.Schema.Table(typeof(TRow))
           from descriptor in table.BlobColumn(column, writable: true)
           from sized in Fault.Unless(allocateBytes.ForAll(static bytes => bytes is >= 0 and <= int.MaxValue), DataReason.Invalid,
               (Row: typeof(TRow), Column: descriptor.MemberName, Bytes: allocateBytes))
           let tableName = table.Descriptor.Name.Name
           let columnName = descriptor.ColumnName
           let allocate = $"UPDATE {tableName.Quoted()} SET {columnName.Quoted()} = zeroblob(@length) WHERE {table.RowId.Quoted()} = @rowId"
           let probe = $"SELECT typeof({columnName.Quoted()}) FROM {tableName.Quoted()} WHERE {table.RowId.Quoted()} = @rowId"
           from plan in Session(SqlAccess.Write, (db, _) => allocateBytes.Match(
               Some: bytes => IO.liftAsync(env => db.ExecuteAsync(
                       allocate,
                       env.Token,
                       new DataParameter("length", bytes, DataType.Int64),
                       new DataParameter("rowId", rowId, DataType.Int64)))
                   .Bind(updated => IO.lift(Fault.Unless(updated > 0, DataReason.NotFound, (Table: tableName, Column: columnName, RowId: rowId)))),
               None: () =>
                   from cellType in IO.liftAsync(env => db.QueryToArrayAsync<string>(probe, env.Token, new DataParameter("rowId", rowId, DataType.Int64)))
                   from found in guard<Error>(cellType.Length > 0, () => Fault.Of(DataReason.NotFound, (Table: tableName, Column: columnName, RowId: rowId)))
                   from isBlob in guard<Error>(string.Equals(cellType[0], "blob", StringComparison.Ordinal),
                       () => Fault.Of(DataReason.Invalid, (Table: tableName, Column: columnName, RowId: rowId, Type: cellType[0])))
                   select unit)
               .Bind(_ => IO.lift(() => new SqliteBlob((SqliteConnection)db.OpenDbConnection(), tableName, columnName, rowId, readOnly: false))
                   .Using(blob => IO.liftVAsync(env => write(blob, env.Token)))),
               Some(IsolationLevel.Serializable), scope)
           select plan;

    // --- [SCHEMA]

    protected override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode)
        => mode switch {
            SchemaMode.PlanOnly => Session(SqlAccess.Read, (db, _) => Database.Schema.Reconcile(db, mode), Some(IsolationLevel.Serializable)),
            SchemaMode.ApplySafe or SchemaMode.ApplyAllowRebuild => Session(SqlAccess.Direct, (db, _) => Database.Schema.Reconcile(db, mode)),
        };

    protected override Fin<IO<IO<Seq<MaintenanceStep>>>> Maintain(MaintenanceMode mode, Retention retention) {
        return Fault.Unless(retention.SilentSubscribers.IsNone, DataReason.Unsupported, (Engine: typeof(SqliteInterpreter), retention.SilentSubscribers))
            .Bind(_ => Session(SqlAccess.Write, MaintainDatabase));

        IO<Seq<MaintenanceStep>> MaintainDatabase(DataConnection db, Instant at)
            => from cleared in Cleared<long>(db, at, mode, retention)
               from merged in Database.Schema.Merged(db, mode)
               from freed in IO.liftAsync(env => db.ExecuteAsync<long>("SELECT freelist_count FROM pragma_freelist_count", env.Token))
               from settled in when(mode is MaintenanceMode.Apply, db.Executed("PRAGMA incremental_vacuum; PRAGMA optimize;"))
               from found in Database.Schema.Damaged(db)
               select cleared + merged + Emptied("freelist", freed) + found;
    }

    // --- [EVENTS]

    protected override Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags)
        => from codec in Codec<TEvent>()
           from encoded in (Fault.Unless(!when.Exists(static rule => rule is Precondition.Matching), DataReason.Unsupported, (Stream: stream, When: when)),
                   Fault.Unless(!tags.Exists(static tag => tag.Kind.Contains('\u001F', StringComparison.Ordinal)), DataReason.Invalid, (Stream: stream, Tags: tags)),
                   events.Traverse(codec.Encode).As())
               .Apply(static (_, _, payloads) => payloads)
               .As()
           from plan in Session(
               SqlAccess.Write,
               (db, at) => Append(db, at, stream, typeof(TEvent).ToString(), encoded, when, tags),
               Some(IsolationLevel.Serializable))
           select plan;

    private static IO<StreamReceipt> Append(DataConnection db, Instant at, StreamKey stream, string type, Seq<EncodedBytes> encoded, Option<Precondition> condition,
        Seq<(string Kind, string Value)> tags)
        => from held in IO
               .liftAsync(env => db.GetTable<EventRow>().Where(row => row.Stream == stream).MaxAsync(static row => (long?)row.Version, env.Token))
               .Map(static version => Optional(version))
           from admitted in IO.lift(condition
               .Traverse(rule => rule switch {
                   Precondition.Absent => Fault.Unless(held.IsNone, DataReason.Taken, (Stream: stream, When: rule)),
                   Precondition.Exists => Fault.Unless(held.IsSome, DataReason.NotFound, (Stream: stream, When: rule)),
                   Precondition.AtVersion { Version: var version } => Fault.Unless(held.IfNone(0L) == version, DataReason.Conflict, (Stream: stream, When: rule, Held: held)),
                   Precondition.Matching => Fault.Of(DataReason.Unsupported, (Stream: stream, When: rule)),
               })
               .As())
           let start = held.IfNone(0L)
           let inserts = new Upsert<EventRow>(db)
           from sequences in inserts
               .Into(
                   encoded.Map((data, offset) => new EventRow(Sequence: 0L, stream, start + offset + 1L, type, data.Bytes, at)),
                   tail: Some($"RETURNING {inserts.Quoted(nameof(EventRow.Sequence))}"))
               .MapM(statement => IO.liftAsync(env => db.QueryToArrayAsync<long>(statement.Sql, env.Token, statement.Cells)))
               .Map(static chunks => chunks.Bind(static chunk => toSeq(chunk)).Strict())
           from complete in IO.lift(Fault.Unless(sequences.Count == encoded.Count, DataReason.Conflict, (Stream: stream, Expected: encoded.Count, Actual: sequences.Count)))
           from tagged in when(!tags.IsEmpty, IO
               .liftAsync(env => db.BulkCopyAsync(sequences.Bind(sequence => tags.Map(tag => new EventTagRow(tag.Kind, tag.Value, sequence))), env.Token))
               .Map(static _ => unit))
           select new StreamReceipt(stream, start + sequences.Count, sequences.Max(0L));

    protected override Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit) => Codec<TEvent>().Bind(codec => Session(SqlAccess.Read, (db, _) => Read(db, codec, stream, tags, fromSequence, limit), Some(IsolationLevel.Serializable)));

    private static IO<Seq<RecordedEvent<TEvent>>> Read<TEvent>(DataConnection db, StoreCodec<TEvent> codec, Option<StreamKey> stream, Seq<(string Kind, string Value)> tags,
        long fromSequence, Option<int> limit) where TEvent : class {
        string type = typeof(TEvent).ToString();
        IQueryable<EventRow> matching = stream.Fold(
            db.GetTable<EventRow>().Where(row => row.Sequence > fromSequence && row.Type == type),
            static (rows, key) => rows.Where(row => row.Stream == key));
        ITable<EventTagRow> tagRows = db.GetTable<EventTagRow>();
        IQueryable<EventRow> ordered = tags.Fold(matching, (rows, tag) => rows.Where(row => tagRows
                .Any(held => held.Sequence == row.Sequence && held.Kind == tag.Kind && held.Value == tag.Value)))
            .OrderBy(static row => row.Sequence);
        IQueryable<EventRow> page = limit.Fold(ordered, static (rows, count) => rows.Take(count));
        return from events in IO.liftAsync(env => page.ToArrayAsync(env.Token))
               from labels in events.Length is 0
                   ? IO.pure<EventTagRow[]>([])
                   : IO.liftAsync(env => tagRows.Where(tag => page.Select(static row => row.Sequence).Contains(tag.Sequence))
                       .OrderBy(static tag => tag.Kind).ThenBy(static tag => tag.Value).ToArrayAsync(env.Token))
               let bySequence = labels.ToLookup(static tag => tag.Sequence, static tag => (tag.Kind, tag.Value))
               from decoded in IO.lift(toSeq(events).Traverse(row => Decode(row, toSeq(bySequence[row.Sequence]))).As())
               select decoded;

        Fin<RecordedEvent<TEvent>> Decode(EventRow row, Seq<(string Kind, string Value)> labels)
            => codec.Decode(new EncodedBytes(CodecKind.Json, row.Data))
                .Map(data => new RecordedEvent<TEvent>(
                    row.Stream,
                    row.Version,
                    row.Sequence,
                    row.At,
                    data,
                    labels));
    }

    private Fin<StoreCodec<TEvent>> Codec<TEvent>() => Try.lift(() => StoreCodec.Json<TEvent>(Database.Json)).Run().MapFail(static error => Fault.Of(DataReason.Invalid, typeof(TEvent), inner: error));

    // --- [SEARCH]

    protected override Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit)
        => (Database.Schema.Table(typeof(TRow)), filter.Traverse(held => held.Predicate(Mapping)).As())
            .Apply(static (table, predicate) => (table, predicate))
            .As()
            .Bind(search => Searched<TRow, long>(
                mode,
                limit,
                search.table.RowId,
                search.table.Lexical.ToSeq().Bind(static index => index.Columns.Map(static entry => entry.Column)),
                search.predicate,
                (rowId, lexemes, depth) => Worded(search.table, rowId, lexemes, search.predicate, depth),
                (rowId, embedding, depth) => Embedded(search.table, rowId, embedding, search.predicate, mode.VectorSearch, depth),
                search.table.Vector.Map(static vector => vector.Metric)));

    protected override Fin<IO<IO<Unit>>> RebuildIndex<TRow>()
        => from table in Database.Schema.Table(typeof(TRow))
           from indexed in Fault.Unless(table.Lexical.IsSome || table.Vector.IsSome, DataReason.Invalid, (Table: table.Descriptor.Name.Name, Row: typeof(TRow)))
           from vectorReady in Fault.Unless(table.Vector.IsNone || Database.Schema.Vec0.IsSome, DataReason.Unavailable, (Row: typeof(TRow), Extension: "vec0"))
           from plan in Session(SqlAccess.Write, (db, _) => Rebuild(db, table), Some(IsolationLevel.Serializable))
           select plan;

    private static IO<Unit> Rebuild(DataConnection db, SqliteTable table) {
        return from words in table.Lexical.Traverse(Reindex).As()
               from vectors in table.Vector.ToSeq().Bind(vector => vector.Refill(table.Descriptor.Name.Name, table.RowId)).MapM(db.Executed)
               select unit;

        IO<Unit> Reindex(SqliteLexical lexical) => IO.liftAsync(env => db.FTS5RebuildAsync(lexical.Rows(db), env.Token).ToUnit());
    }

    // --- [LEXICAL]

    private static Fin<Func<DataConnection, IO<Seq<(long Row, double Score)>>>> Worded<TRow>(SqliteTable table, Expression<Func<TRow, long>> rowId,
        Seq<(string Text, bool IsPhrase, bool IsExcluded)> lexemes, Option<Expression<Func<TRow, bool>>> predicate, int depth) where TRow : class
        => from index in table.Lexical.ToFin(Fault.Of(DataReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Lexical))))
           let match = string.Join(' ', lexemes
               .OrderBy(static lexeme => lexeme.IsExcluded)
               .Select(static lexeme => lexeme.IsExcluded ? $"NOT {lexeme.Text.Quoted()}" : lexeme.Text.Quoted()))
           select new Func<DataConnection, IO<Seq<(long Row, double Score)>>>(db => IO
               .liftAsync(env => predicate
                   .Map(test => db.GetTable<TRow>().Where(test).Select(rowId))
                   .Fold(
                       index.Rows(db).Where(row => Sql.Ext.SQLite().Match(row, match)),
                       static (matches, rows) => matches.Where(row => rows.Contains(row.RowId)))
                   .Select(StoreMapping.Project(index.Score, static (row, score) => new { row.RowId, Score = score }))
                   .OrderByDescending(static hit => hit.Score)
                   .ThenBy(static hit => hit.RowId)
                   .Take(depth)
                   .ToArrayAsync(env.Token))
               .Map(static found => toSeq(found).Map(static hit => (hit.RowId, hit.Score))));

    // --- [VECTOR]

    private Fin<Func<DataConnection, IO<Seq<(long Row, double Score)>>>> Embedded<TRow>(SqliteTable table, Expression<Func<TRow, long>> rowId,
        ReadOnlyMemory<float> embedding, Option<Expression<Func<TRow, bool>>> predicate, VectorSearchMode searchMode, int depth) where TRow : class
        => from index in table.Vector.ToFin(Fault.Of(DataReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Vector))))
           from loaded in Fault.Unless(Database.Schema.Vec0.IsSome, DataReason.Unavailable, (Row: table.Descriptor.ObjectType, Extension: "vec0"))
           from sized in Fault.Unless(embedding.Length == index.Dimensions, DataReason.Invalid, (Row: table.Descriptor.ObjectType, index.Dimensions, embedding.Length))
           let query = SqliteStorage.Bytes(embedding)
           let vector = index.Column.Value<TRow, byte[]>()
           let present = index.Column.IsNotNull<TRow>()
           let distance = $"vec_distance_{index.Distance}({{0}}, {{1}})"
           let scan = searchMode is VectorSearchMode.Exact || predicate.IsSome || depth > 4096
           select new Func<DataConnection, IO<Seq<(long Row, double Score)>>>(db => IO
               .liftAsync(env => (scan
                       ? predicate
                           .Fold(db.GetTable<TRow>().AsQueryable(), static (rows, test) => rows.Where(test))
                           .Where(present)
                           .Select(StoreMapping.Project(rowId, vector, (id, cell) => new { RowId = id, Distance = Sql.Expr<double>(distance, cell, query) }))
                           .OrderBy(static row => row.Distance)
                           .ThenBy(static row => row.RowId)
                           .Take(depth)
                       : db.GetTable<VectorRow>().TableName(index.Name)
                           .Where(row => Sql.Expr<bool>($"{row.Embedding} MATCH {query}") && row.K == depth)
                           .OrderBy(static row => row.Distance)
                           .Select(static row => new { row.RowId, row.Distance }))
                   .ToArrayAsync(env.Token))
               .Map(found => toSeq(found).Map(hit => (hit.RowId, SearchIndex.Similarity(index.Metric, hit.Distance)))));
}

file sealed class SqliteInterrupt : IDisposable {
    private readonly sqlite3? _handle;
    private readonly CancellationTokenRegistration _registration;

    internal SqliteInterrupt(SqliteConnection connection, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        if (token.CanBeCanceled && connection.Handle is { IsClosed: false, IsInvalid: false } handle) {
            _handle = handle;
            raw.sqlite3_progress_handler(handle, 1_000, static state => state is CancellationToken cancel && cancel.IsCancellationRequested ? 1 : 0, token);
            _registration = token.UnsafeRegister(static state => {
                if (state is sqlite3 { IsClosed: false, IsInvalid: false } active)
                    raw.sqlite3_interrupt(active);
            }, handle);
        }
    }

    public void Dispose() {
        _registration.Dispose();
        if (_handle is { IsClosed: false, IsInvalid: false } handle)
            raw.sqlite3_progress_handler(handle, 0, func: null, v: null);
    }
}
