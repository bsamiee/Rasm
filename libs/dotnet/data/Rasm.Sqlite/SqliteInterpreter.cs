using System.Collections.Concurrent;
using System.Data;
using System.Data.Common;
using System.Globalization;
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
using Rasm.Sqlite.Connections;
using Rasm.Sqlite.Schema;
using Rasm.Sqlite.Search;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Sqlite;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class SqliteInterpreter(IO<Instant> now, SqliteDatabase database, JsonSerializerOptions json, Option<(DataConnection Db, Scope Scope)> ambient)
    : SqlInterpreter(now, s_dialect, database, ambient) {
    private static readonly ConditionalWeakTable<StoreSchema, ConcurrentDictionary<Option<string>, Lazy<Fin<SqliteSchema>>>> s_schemas = [];
    private static readonly HashMap<int, StorageReason> s_reasons = toHashMap(Seq<(StorageReason Reason, Seq<int> Codes)>(
            (StorageReason.Contended, [raw.SQLITE_BUSY, raw.SQLITE_LOCKED]),
            (StorageReason.Unavailable, [raw.SQLITE_IOERR, raw.SQLITE_FULL, raw.SQLITE_CANTOPEN, raw.SQLITE_NOMEM, raw.SQLITE_PROTOCOL, raw.SQLITE_NOLFS]),
            (StorageReason.Taken, [raw.SQLITE_CONSTRAINT_UNIQUE, raw.SQLITE_CONSTRAINT_PRIMARYKEY, raw.SQLITE_CONSTRAINT_ROWID]),
            (StorageReason.Invalid, [raw.SQLITE_CONSTRAINT, raw.SQLITE_TOOBIG, raw.SQLITE_MISMATCH, raw.SQLITE_RANGE]),
            (StorageReason.Corrupt, [raw.SQLITE_CORRUPT, raw.SQLITE_NOTADB]),
            (StorageReason.AccessDenied, [raw.SQLITE_PERM, raw.SQLITE_READONLY, raw.SQLITE_AUTH]))
        .Bind(static row => row.Codes.Map(code => (code, row.Reason))));
    private static readonly SqlDialect s_dialect = new(SQLiteTools.GetDataProvider(SQLiteProvider.Microsoft), FaultedSqlite) { TablePrefix = "_" };

    protected override MappingSchema Mapping => database.Schema.Mapping;

    protected override StoreCapabilities Capabilities => base.Capabilities | StoreCapabilities.Maintain | StoreCapabilities.Events | StoreCapabilities.Search;

    // --- [LIFECYCLE]

    internal static IO<StoreInterpreter> Open(SqliteAddress address, IO<Instant> now)
        => SqliteDatabase.OffUi(
            from baseBuilder in IO.lift(() => address.Path.Match(
                Some: static path => new SqliteConnectionStringBuilder { DataSource = path.To(), ForeignKeys = true },
                None: static () => new SqliteConnectionStringBuilder { DataSource = $"/{Guid.CreateVersion7():N}", Vfs = "memdb", ForeignKeys = true }))
            let busyMs = address.BusyTimeout.Match(
                Some: static span => int.CreateSaturating(double.Ceiling(span.TotalMilliseconds)),
                None: () => baseBuilder.DefaultTimeout * 1000)
            let source = new SqliteConnectionStringBuilder(baseBuilder.ConnectionString) { DefaultTimeout = -1 }.ConnectionString
            let reader = new SqliteConnectionStringBuilder(source) { Mode = SqliteOpenMode.ReadOnly, Pooling = address.PoolReaders }.ConnectionString
            let writerSource = new SqliteConnectionStringBuilder(source) { Pooling = false }.ConnectionString
            let json = address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()))
            from opened in SqliteDatabase.Connect(writerSource, None, busyMs)
                .MapFail(s_dialect.MapFault)
                .Transferring(writer => OpenDatabase(address, writer, reader, busyMs))
                .Transferring(database => new SqliteInterpreter(now, database, json, None).Ready())
            select opened);

    private static IO<SqliteDatabase> OpenDatabase(SqliteAddress address, SqliteConnection writer, string reader, int busyMs)
        => from handle in IO.lift(SqliteDatabase.Handle(writer))
           from schema in IO.lift(() => MappingFor(address.Schema.IfNone(StoreSchema.Empty), SqliteNative.Vector(writer)))
           select new SqliteDatabase(address, s_dialect, schema, writer, handle, reader, busyMs);

    private static Fin<SqliteSchema> MappingFor(StoreSchema schema, Option<string> module)
        => s_schemas.GetOrCreateValue(schema).GetOrAdd(module,
            static (extension, declared) => new Lazy<Fin<SqliteSchema>>(() => SqliteSchema.Of(Owned(declared, s_dialect), s_dialect, extension)), schema).Value;

    private IO<StoreInterpreter> Ready() {
        IO<Unit> schema = ApplySchema(SchemaMode.ApplySafe).Map(unit)
            | @catch(StorageReason.SchemaBlocked.IsCauseOf, static _ => unitIO);
        return (database.Session(SqlAccess.Direct, None, Prepared) >> schema).Map<StoreInterpreter>(_ => this).MapFail(Faulted);
    }

    private IO<Unit> Prepared(DataConnection db)
        => from vacuum in db.Executed("PRAGMA auto_vacuum = INCREMENTAL;")
           from journal in when(database.Address.Path.IsSome,
               IO.lift(() => db.Execute<string>("PRAGMA main.journal_mode = WAL;"))
                   .Bind(mode => IO.lift(Fault.Unless(string.Equals(mode, "wal", StringComparison.OrdinalIgnoreCase),
                       StorageReason.Unavailable, (Expected: "wal", Actual: mode))))).As()
           from synchronous in (database.Address.Synchronous || Some(SqliteSynchronous.Normal).Filter(_ => database.Address.Path.IsSome))
               .Traverse(level => db.Executed($"PRAGMA synchronous = {level};")).As()
           from checkpoint in database.Address.WalAutoCheckpointPages
               .Traverse(pages => db.Executed(string.Create(CultureInfo.InvariantCulture, $"PRAGMA wal_autocheckpoint = {pages};"))).As()
           from optimized in db.Executed("PRAGMA optimize = 0x10002;").MapFail(Faulted)
               | @catch(StorageReason.Contended.IsCauseOf, static _ => IO.pure(unit))
           select unit;

    // --- [SESSIONS]

    protected override StoreInterpreter Joined(IO<Instant> now, DataConnection db, Scope scope) => new SqliteInterpreter(now, database, json, Some((db, scope)));

    protected override IO<T> Opened<T>(SqlAccess access, Option<IsolationLevel> isolation, Func<DataConnection, IO<T>> body)
        => database.Session(access, isolation, body);

    protected override IO<T> InSession<T>(DataConnection db, Func<IO<T>> body)
        => from connection in IO.lift(() => (SqliteConnection)db.OpenDbConnection())
           from handle in IO.lift(SqliteDatabase.Handle(connection))
           from active in IO.lift(database.Active(handle))
           from result in base.InSession(db, body)
           select result;

    protected override IO<T> WithSavepoint<T>(DataConnection db, DbTransaction transaction, Func<IO<T>> work)
        => database.Savepoint(db, transaction, work);

    // --- [MAINTENANCE]

    internal Fin<Execution<Unit>> Backup(FilePath destination, TimeProvider clock, int pagesPerStep, Option<Scope> scope)
        => (Fault.Unless(scope.IsNone && AmbientScope.IsNone, StorageReason.Unsupported, (Operation: nameof(Backup), Scope: scope || AmbientScope)),
                Fault.Unless(pagesPerStep >= 1, StorageReason.Invalid, (Operation: nameof(Backup), PagesPerStep: pagesPerStep)))
            .Apply((_, _) => Execution.Direct(FilePublication.WritePath(destination, staged =>
                database.Session(SqlAccess.Read, None, db => SqliteBackup.Copy((SqliteConnection)db.OpenDbConnection(),
                    staged, destination, pagesPerStep, database.BusyTimeoutMs, clock))).MapFail(Faulted), _ => destination))
            .As();

    internal Fin<Execution<(int LogPages, int CheckpointedPages)>> Checkpoint(SqliteCheckpoint mode, Option<Scope> scope)
        => from valid in Fault.Unless(Enum.IsDefined(mode), StorageReason.Invalid, (typeof(SqliteAddress), mode))
           from onDisk in Fault.Unless(database.Address.Path.IsSome, StorageReason.Unsupported, (typeof(SqliteAddress), mode))
           from plan in Session(SqlAccess.Direct, db => Checkpointed(db, mode), scope: scope)
           select plan;

    private static IO<(int LogPages, int CheckpointedPages)> Checkpointed(DataConnection db, SqliteCheckpoint mode)
        => from connection in IO.lift(() => (SqliteConnection)db.OpenDbConnection())
           from handle in IO.lift(SqliteDatabase.Handle(connection))
           from pages in IO.lift(() => {
               SqliteException.ThrowExceptionForRC(raw.sqlite3_wal_checkpoint_v2(handle, connection.Database, (int)mode, out int log, out int moved), handle);
               return (LogPages: log, CheckpointedPages: moved);
           })
           select pages;

    internal Fin<Execution<Unit>> Optimize(Option<Scope> scope)
        => Session(SqlAccess.Direct, static (db, _) => db.Executed("PRAGMA optimize;"), scope: scope);

    protected override Fin<Execution<Seq<SchemaStep>>> Reconcile(SchemaMode mode)
        => mode switch {
            SchemaMode.PlanOnly => Session(SqlAccess.Read, database.Schema.Inspect, Some(IsolationLevel.Serializable)),
            SchemaMode.ApplySafe or SchemaMode.ApplyAllowRebuild => Execution.Direct(ApplySchema(mode).MapFail(Faulted), static applied => applied),
        };

    private IO<Seq<SchemaStep>> ApplySchema(SchemaMode mode)
        => database.Session(SqlAccess.Write, None, db => database.Schema.Apply(db, mode), suspendForeignKeys: true);

    protected override Fin<Execution<Seq<MaintenanceStep>>> Maintain(MaintenanceMode mode, Retention retention) {
        return Fault.Unless(retention.SilentSubscribers.IsNone, StorageReason.Unsupported, (Engine: typeof(SqliteInterpreter), retention.SilentSubscribers))
            .Bind(_ => Session(SqlAccess.Write, MaintainDatabase));

        IO<Seq<MaintenanceStep>> MaintainDatabase(DataConnection db, Instant at)
            => from cleared in Cleared<long>(db, at, mode, retention)
               from merged in database.Schema.Merged(db, mode)
               from freed in IO.liftAsync(env => db.ExecuteAsync<long>("SELECT freelist_count FROM pragma_freelist_count", env.Token))
               from settled in when(mode is MaintenanceMode.Apply, db.Executed("PRAGMA incremental_vacuum; PRAGMA optimize;"))
               from found in database.Schema.Damaged(db)
               select cleared + merged + Emptied("freelist", freed) + found;
    }

    // --- [BLOBS]

    internal Fin<Execution<TResult>> Blob<TRow, TResult>(ColumnRef<TRow> column, long rowId, Func<SqliteBlob, CancellationToken, ValueTask<TResult>> consume,
        bool writable, Option<long> allocateBytes, Option<Scope> scope) where TRow : class {
        return from table in database.Schema.Table(typeof(TRow))
               from descriptor in table.BlobColumn(column, writable)
               from sized in Fault.Unless(allocateBytes.ForAll(static bytes => bytes is >= 0 and <= int.MaxValue), StorageReason.Invalid,
                   (Row: typeof(TRow), Column: descriptor.MemberName, Bytes: allocateBytes))
               from plan in Session(writable ? SqlAccess.Write : SqlAccess.Read, db => Stream(db, table, descriptor), Some(IsolationLevel.Serializable), scope)
               select plan;

        IO<TResult> Stream(DataConnection db, SqliteTable table, ColumnDescriptor descriptor) {
            string tableName = table.Descriptor.Name.Name;
            string columnName = descriptor.ColumnName;
            DataParameter key = new("rowId", rowId, DataType.Int64);
            return allocateBytes.Match(Some: Allocate, None: Existing)
                .Bind(_ => IO.lift(() => new SqliteBlob((SqliteConnection)db.OpenDbConnection(), tableName, columnName, rowId, readOnly: !writable)).Using(Consume));

            IO<Unit> Allocate(long bytes)
                => IO.liftAsync(env => db.ExecuteAsync(
                        $"UPDATE {tableName.Quoted()} SET {columnName.Quoted()} = zeroblob(@length) WHERE {table.RowId.Quoted()} = @rowId",
                        env.Token, new DataParameter("length", bytes, DataType.Int64), key))
                    .Bind(updated => IO.lift(Fault.Unless(updated > 0, StorageReason.NotFound, (Table: tableName, Column: columnName, RowId: rowId))));

            IO<Unit> Existing()
                => from stored in IO.liftAsync(env => db.ExecuteAsync<string?>(
                       $"SELECT typeof({columnName.Quoted()}) FROM {tableName.Quoted()} WHERE {table.RowId.Quoted()} = @rowId", env.Token, key))
                   from found in guard<Error>(stored is not null, () => Fault.Of(StorageReason.NotFound, (Table: tableName, Column: columnName, RowId: rowId)))
                   from isBlob in guard<Error>(stored is "blob",
                       () => Fault.Of(StorageReason.Invalid, (Table: tableName, Column: columnName, RowId: rowId, Type: stored)))
                   select unit;
        }

        IO<TResult> Consume(SqliteBlob blob) => IO.token.Bind(token => IO.liftVAsync(() => consume(blob, token)));
    }

    // --- [EVENTS]

    protected override Fin<Execution<StreamReceipt>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags)
        => from codec in Codec<TEvent>()
           from encoded in (Fault.Unless(!when.Exists(static rule => rule is Precondition.Matching), StorageReason.Unsupported, (Stream: stream, When: when)),
                   Fault.Unless(!tags.Exists(static tag => tag.Kind.Contains('\u001F', StringComparison.Ordinal)), StorageReason.Invalid, (Stream: stream, Tags: tags)),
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
                   Precondition.Absent => Fault.Unless(held.IsNone, StorageReason.Taken, (Stream: stream, When: rule)),
                   Precondition.Exists => Fault.Unless(held.IsSome, StorageReason.NotFound, (Stream: stream, When: rule)),
                   Precondition.AtVersion { Version: var version } => Fault.Unless(held.IfNone(0L) == version, StorageReason.Conflict, (Stream: stream, When: rule, Held: held)),
                   Precondition.Matching => Fault.Of(StorageReason.Unsupported, (Stream: stream, When: rule)),
               })
               .As())
           let start = held.IfNone(0L)
           let next = start + encoded.Count
           from inserted in IO.liftAsync(env => db.BulkCopyAsync(
               encoded.Map((data, offset) => new EventRow(0, stream, start + offset + 1L, type, data.Bytes, at)), env.Token))
           from sequences in IO.liftAsync(env => db.GetTable<EventRow>()
               .Where(row => row.Stream == stream && row.Version > start && row.Version <= next)
               .Select(static row => row.Sequence).ToArrayAsync(env.Token)).Map(toSeq)
           from complete in IO.lift(Fault.Unless(sequences.Count == encoded.Count, StorageReason.Conflict, (Stream: stream, Expected: encoded.Count, Actual: sequences.Count)))
           from tagged in when(!tags.IsEmpty, IO
               .liftAsync(env => db.BulkCopyAsync(sequences.Bind(sequence => tags.Map(tag => new EventTagRow(tag.Kind, tag.Value, sequence))), env.Token))
               .Map(static _ => unit))
           select new StreamReceipt(stream, next, sequences.Max(0L));

    protected override Fin<Execution<Seq<RecordedEvent<TEvent>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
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
                .Map(data => new RecordedEvent<TEvent>(row.Stream, row.Version, row.Sequence, row.At, data, labels));
    }

    private Fin<StoreCodec<TEvent>> Codec<TEvent>() => Try.lift(() => StoreCodec.Json<TEvent>(json)).Run().MapFail(static error => Fault.Of(StorageReason.Invalid, typeof(TEvent), inner: error));

    // --- [SEARCH]

    protected override Fin<Execution<Seq<Hit<TRow>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit)
        => (database.Schema.Table(typeof(TRow)), filter.Traverse(held => held.Predicate(Mapping)).As())
            .Apply(static (table, predicate) => (table, predicate))
            .As()
            .Bind(search => Searched<TRow, long>(
                mode,
                limit,
                search.table.RowId,
                search.table.Lexical.ToSeq().Bind(static index => index.Columns.Map(static entry => entry.Column)),
                search.predicate,
                (rowId, lexemes, depth) => IndexQueries.Worded(search.table, rowId, lexemes, search.predicate, depth),
                (rowId, embedding, depth) => IndexQueries.Embedded(database.Schema.Vec0.IsSome, search.table, rowId, embedding, search.predicate, mode.VectorSearch, depth),
                search.table.Vector.Map(static vector => vector.Metric)));

    protected override Fin<Execution<Unit>> RebuildIndex<TRow>()
        => from table in database.Schema.Table(typeof(TRow))
           from indexed in Fault.Unless(table.Lexical.IsSome || table.Vector.IsSome, StorageReason.Invalid, (Table: table.Descriptor.Name.Name, Row: typeof(TRow)))
           from vectorReady in Fault.Unless(table.Vector.IsNone || database.Schema.Vec0.IsSome, StorageReason.Unavailable, (Row: typeof(TRow), Extension: "vec0"))
           from plan in Session(SqlAccess.Write, (db, _) => table.Refills(hasVec0: true).IterM(statement => db.Executed(statement.Sql)), Some(IsolationLevel.Serializable))
           select plan;

    // --- [FAULTS]

    private static Error FaultedSqlite(Error error)
        => error is ManyErrors group ? Error.Many(group.Errors.Map(FaultedSqlite)) : error.Exception
            .Bind(Unwrapped)
            .Bind(sqlite => sqlite.SqliteErrorCode is raw.SQLITE_INTERRUPT
                ? Some(Errors.Cancelled)
                : (s_reasons.Find(sqlite.SqliteExtendedErrorCode) || s_reasons.Find(sqlite.SqliteErrorCode))
                    .Map<Error>(reason => Fault.Of(reason, typeof(SqliteInterpreter), inner: error)))
            .IfNone(error);

    private static Option<SqliteException> Unwrapped(Exception thrown)
        => thrown is SqliteException sqlite ? Some(sqlite) : Optional(thrown.InnerException).Bind(Unwrapped);
}
