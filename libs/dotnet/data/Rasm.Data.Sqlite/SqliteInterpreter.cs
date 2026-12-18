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
    string Reader, Option<int> BusyTimeoutMs) : IAsyncDisposable {
    internal Microsoft.VisualStudio.Threading.AsyncSemaphore Gate { get; } = new(1);

    internal DataOptions Options { get; } = new DataOptions().UseMappingSchema(Schema.Mapping)
        .UseBulkCopyMaxParametersForBatch(raw.sqlite3_limit(Writer.Handle, raw.SQLITE_LIMIT_VARIABLE_NUMBER, -1));

    internal static Fin<sqlite3> Handle(SqliteConnection connection)
        => Optional(connection.Handle).Filter(static held => !held.IsClosed && !held.IsInvalid)
            .ToFin(Fault.Of(DataReason.Unavailable, typeof(SqliteConnection)));

    public ValueTask DisposeAsync()
        => new(use(IO.liftAsync(env => Gate.EnterAsync(env.Token)))
            .Bind(_ => IO.lift(() => new DataConnection(Options.UseConnection(Dialect.Provider, Writer, disposeConnection: true))).Using(db =>
                use(() => new SqliteConnection(Reader))
                    .Bind(readers => IO.lift(() => SqliteConnection.ClearPool(readers)))
                    .Bind(_ => db.Executed("PRAGMA optimize;"))))
            .Bracket()
            .Ensuring(IO.lift(Gate.Dispose))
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

    internal static IO<StoreInterpreter> Open(SqliteAddress address, IO<Instant> now, Option<string> vector)
        => from schema in IO.lift(() => s_schemas.GetValue(address.Schema.IfNone(StoreSchema.Empty), declared => new Lazy<Fin<SqliteSchema>>(
               () => SqliteSchema.Of(Owned(declared, s_dialect), s_dialect, vector))).Value)
           let source = address.BusyTimeout.Fold(
               address.Path.Match(
                   Some: static path => new SqliteConnectionStringBuilder { DataSource = path.To(), ForeignKeys = true },
                   None: static () => new SqliteConnectionStringBuilder { DataSource = $"/{Guid.CreateVersion7():N}", Vfs = "memdb", ForeignKeys = true }),
               static (held, span) => new SqliteConnectionStringBuilder(held.ConnectionString) {
                   DefaultTimeout = int.Max(1, int.CreateSaturating(double.Ceiling(span.TotalSeconds))),
               }).ConnectionString
           let busyMs = address.BusyTimeout.Map(static span => int.CreateSaturating(double.Ceiling(span.TotalMilliseconds)))
           let reader = new SqliteConnectionStringBuilder(source) { Mode = SqliteOpenMode.ReadOnly, Pooling = address.PoolReaders }.ConnectionString
           let writerSource = new SqliteConnectionStringBuilder(source) { Pooling = false }.ConnectionString
           let json = address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()))
           from opened in (
               from writer in use(Connected(writerSource, schema.Vec0, busyMs).MapFail(s_dialect.MapFault))
               let database = new SqliteDatabase(address, s_dialect, schema, json, writer, reader, busyMs)
               from gate in use(() => database.Gate)
               let interpreter = new SqliteInterpreter(now, database, None)
               from prepared in interpreter.Opened(SqlAccess.Direct, None, interpreter.Prepared).MapFail(interpreter.Faulted)
               select (StoreInterpreter)interpreter).BracketFail()
           select opened;

    private IO<Unit> Prepared(DataConnection db)
        => from vacuum in db.Executed("PRAGMA auto_vacuum = INCREMENTAL;")
           from journal in when(Database.Address.Path.IsSome, Wal(db)).As()
           from synchronous in (Database.Address.Synchronous || Some(SqliteSynchronous.Normal).Filter(_ => Database.Address.Path.IsSome))
               .Traverse(level => db.Executed($"PRAGMA synchronous = {level};")).As()
           from checkpoint in Database.Address.WalAutoCheckpointPages
               .Traverse(pages => db.Executed(string.Create(CultureInfo.InvariantCulture, $"PRAGMA wal_autocheckpoint = {pages};"))).As()
           from optimized in db.Executed("PRAGMA optimize = 0x10002;").MapFail(Faulted)
               | @catch(DataReason.Contended.IsCauseOf, static _ => IO.pure(unit))
           from applied in Database.Schema.Reconcile(db, SchemaMode.ApplySafe).Map(static _ => unit)
               | @catch(DataReason.SchemaBlocked.IsCauseOf, static _ => IO.pure(unit))
           select unit;

    private static IO<Unit> Wal(DataConnection db)
        => from current in IO.lift(() => db.Execute<string>("PRAGMA journal_mode;"))
           from updated in string.Equals(current, "wal", StringComparison.OrdinalIgnoreCase)
               ? IO.pure(current)
               : IO.lift(() => db.Execute<string>("PRAGMA journal_mode = WAL;"))
           from enabled in guard<Error>(string.Equals(updated, "wal", StringComparison.OrdinalIgnoreCase),
               () => Fault.Of(DataReason.Unavailable, (Expected: "wal", Actual: updated)))
           select unit;

    private static IO<SqliteConnection> Connected(string source, Option<string> vec0, Option<int> busyTimeoutMs)
        => (from connection in use(() => new SqliteConnection(source))
            from opened in IO.lift(connection.Open)
            from handle in IO.lift(SqliteDatabase.Handle(connection))
            from timed in busyTimeoutMs.Traverse(ms => Timeout(handle, ms)).As()
            from extended in vec0.Traverse(module => Load(connection, handle, module)).As()
            select connection).BracketFail();

    private static IO<Unit> Timeout(sqlite3 handle, int milliseconds) => IO.lift(() => SqliteException.ThrowExceptionForRC(raw.sqlite3_busy_timeout(handle, milliseconds), handle));

    private static IO<string> Load(SqliteConnection connection, sqlite3 handle, string module)
        => IO.lift(() => s_extensions.GetValue(handle, _ => {
            connection.LoadExtension(module, "sqlite3_vec_init");
            return module;
        }));

    // --- [SESSIONS]

    protected override StoreInterpreter Joined(IO<Instant> now, DataConnection db, Scope scope) => new SqliteInterpreter(now, Database, Some((db, scope)));

    protected override IO<T> Opened<T>(SqlAccess access, Option<IsolationLevel> isolation, Func<DataConnection, IO<T>> body) {
        IO<SqliteConnection> connection = access switch {
            SqlAccess.Read => use(Connected(Database.Reader, Database.Schema.Vec0, Database.BusyTimeoutMs)),
            SqlAccess.Write or SqlAccess.Direct => use(IO.liftAsync(env => Database.Gate.EnterAsync(env.Token))).Map(_ => Database.Writer),
        };
        return connection.Bind(open => isolation.Traverse(level => use(Begin(open, level, deferred: access is SqlAccess.Read))).As()
            .Bind(transaction => Attached(open, transaction, body))
            .Bracket()).Bracket();
    }

    private static IO<SqliteTransaction> Begin(SqliteConnection connection, IsolationLevel isolation, bool deferred)
        => IO.lift(env => {
            using SqliteInterrupt interrupt = new(connection, env.Token);
            return connection.BeginTransaction(isolation, deferred);
        });

    private IO<T> Attached<T>(SqliteConnection open, Option<SqliteTransaction> transaction, Func<DataConnection, IO<T>> body)
        => IO.lift(() => new DataConnection(transaction.Map(held => Database.Options.UseTransaction(Dialect.Provider, held))
                .IfNone(() => Database.Options.UseConnection(Dialect.Provider, open, disposeConnection: false))))
            .Using(db =>
                from interrupt in use(env => new SqliteInterrupt(open, env.Token))
                from value in body(db)
                from committed in transaction.Traverse(Committed).As()
                select value);

    private static IO<Unit> Committed(SqliteTransaction transaction)
        => IO.lift(env => {
            env.Token.ThrowIfCancellationRequested();
            transaction.Commit();
            return unit;
        });

    private static Option<SqliteException> Unwrapped(Exception thrown)
        => thrown switch {
            SqliteException sqlite => Some(sqlite),
            _ => Optional(thrown.InnerException).Bind(Unwrapped),
        };

    // --- [SNAPSHOTS]

    internal Fin<IO<IO<Unit>>> Backup(FilePath destination, Option<Scope> scope) {
        return Fault.Unless(scope.IsNone, DataReason.Unsupported, (Operation: nameof(Backup), Scope: scope)).Bind(_ => Session(SqlAccess.Read, Snapshot));

        IO<Unit> Snapshot(DataConnection db, Instant at)
            => from live in Database.Address.Path.Traverse(static path => FilePublication.Identity(path, follow: true)).As()
               from target in FilePublication.Identity(destination, follow: true)
               from distinct in guard<Error>(!live.Exists(source => source.IsSome && source == target),
                   () => Fault.Of(DataReason.Invalid, (Operation: nameof(Backup), Destination: destination)))
               from staged in IO.lift(FilePath.From($"{destination.To()}.{Guid.CreateVersion7(Instant.Max(at, NodaConstants.UnixEpoch).ToDateTimeOffset()):N}.tmp"))
               from published in IO.liftAsync(env => db.ExecuteAsync("VACUUM INTO @path", env.Token, new DataParameter("path", staged.To())))
                   .Bind(_ => FilePublication.Publish(staged, destination))
                   .Ensuring(IO.lift(() => File.Delete(staged)))
               select published;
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
           from admitted in IO.lift(Admitted(stream, condition, held))
           let start = held.IfNone(0L)
           let inserts = new Upsert<EventRow>(db)
           from sequences in inserts
               .Into(
                   encoded.Map((data, offset) => new EventRow(Sequence: 0L, stream, start + offset + 1L, type, data.Bytes, at)),
                   tail: Some($"RETURNING {inserts.Quoted(nameof(EventRow.Sequence))}"))
               .MapM(statement => Sequences(db, statement))
               .Map(static chunks => chunks.Bind(static chunk => toSeq(chunk)).Strict())
           from complete in IO.lift(Fault.Unless(sequences.Count == encoded.Count, DataReason.Conflict, (Stream: stream, Expected: encoded.Count, Actual: sequences.Count)))
           from tagged in when(!tags.IsEmpty, IO
               .liftAsync(env => db.BulkCopyAsync(sequences.Bind(sequence => tags.Map(tag => new EventTagRow(tag.Kind, tag.Value, sequence))), env.Token))
               .Map(static _ => unit))
           select new StreamReceipt(stream, start + sequences.Count, sequences.Max(0L));

    private static IO<long[]> Sequences(DataConnection db, (string Sql, DataParameter[] Cells) statement) => IO.liftAsync(env => db.QueryToArrayAsync<long>(statement.Sql, env.Token, statement.Cells));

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

    private static Fin<Unit> Admitted(StreamKey stream, Option<Precondition> condition, Option<long> held)
        => condition
            .Traverse(rule => rule switch {
                Precondition.Absent => Fault.Unless(held.IsNone, DataReason.Taken, (Stream: stream, When: rule)),
                Precondition.Exists => Fault.Unless(held.IsSome, DataReason.NotFound, (Stream: stream, When: rule)),
                Precondition.AtVersion { Version: var version } => Fault.Unless(held.IfNone(0L) == version, DataReason.Conflict, (Stream: stream, When: rule, Held: held)),
                Precondition.Matching => Fault.Of(DataReason.Unsupported, (Stream: stream, When: rule)),
            })
            .As()
            .Map(static _ => unit);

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
                (rowId, lexemes, depth) => Worded(search.table, rowId, lexemes, search.predicate, depth),
                (rowId, embedding, depth) => Embedded(search.table, rowId, embedding, search.predicate, depth)));

    protected override Fin<IO<IO<Unit>>> RebuildIndex<TRow>()
        => from table in Database.Schema.Table(typeof(TRow))
           from indexed in Fault.Unless(table.Lexical.IsSome || table.Vector.IsSome, DataReason.Invalid, (Table: table.Descriptor.Name.Name, Row: typeof(TRow)))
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
                   .Select(row => new { row.RowId, Score = index.Score.Compile()(row) })
                   .OrderByDescending(static hit => hit.Score)
                   .ThenBy(static hit => hit.RowId)
                   .Take(depth)
                   .ToArrayAsync(env.Token))
               .Map(static found => toSeq(found).Map(static hit => (hit.RowId, hit.Score))));

    // --- [VECTOR]

    private static Fin<Func<DataConnection, IO<Seq<(long Row, double Score)>>>> Embedded<TRow>(SqliteTable table, Expression<Func<TRow, long>> rowId,
        ReadOnlyMemory<float> embedding, Option<Expression<Func<TRow, bool>>> predicate, int depth) where TRow : class
        => from index in table.Vector.ToFin(Fault.Of(DataReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Vector))))
           from sized in Fault.Unless(embedding.Length == index.Dimensions, DataReason.Invalid, (Row: table.Descriptor.ObjectType, index.Dimensions, embedding.Length))
           let query = SqliteStorage.Bytes(embedding)
           let vector = index.Column.Value<TRow, byte[]>()
           let present = index.Column.IsNotNull<TRow>()
           let distance = $"vec_distance_{index.Distance}({{0}}, {{1}})"
           let scan = predicate.IsSome || depth > 4096
           select new Func<DataConnection, IO<Seq<(long Row, double Score)>>>(db => IO
               .liftAsync(env => (scan
                       ? predicate
                           .Fold(db.GetTable<TRow>().AsQueryable(), static (rows, test) => rows.Where(test))
                           .Where(present)
                           .Select(row => new { RowId = rowId.Compile()(row), Distance = Sql.Expr<double>(distance, vector.Compile()(row), query) })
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
        if (token.CanBeCanceled && connection.Handle is { } handle) {
            _handle = handle;
            raw.sqlite3_progress_handler(handle, 1_000, static state => ((CancellationToken)state).IsCancellationRequested ? 1 : 0, token);
            _registration = token.UnsafeRegister(static state => raw.sqlite3_interrupt((sqlite3)state!), handle);
        }
    }

    public void Dispose() {
        _registration.Dispose();
        if (_handle is { } handle)
            raw.sqlite3_progress_handler(handle, 0, func: null, v: null);
    }
}
