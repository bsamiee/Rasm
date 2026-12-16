using System.Data;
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

    public ValueTask DisposeAsync()
        => new((
                from entered in use(IO.liftAsync(env => Gate.EnterAsync(env.Token)))
                from db in useAsync(IO.lift(() => new DataConnection(Options.UseConnection(Dialect.Provider, Writer, disposeConnection: true))))
                from readers in use(() => new SqliteConnection(Reader))
                from cleared in IO.lift(() => SqliteConnection.ClearPool(readers))
                from optimized in db.Executed("PRAGMA optimize;")
                select optimized)
            .Bracket()
            .Ensuring(IO.lift(Gate.Dispose))
            .RunSafeAsync()
            .AsTask());
}

internal sealed class SqliteInterpreter(IO<Instant> now, SqliteDatabase database, Option<(DataConnection Db, Scope Scope)> ambient)
    : SqlInterpreter(now, database.Dialect, database, ambient) {
    private static readonly ConditionalWeakTable<sqlite3, string> s_extensions = new();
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
        => from schema in IO.lift(() => SqliteSchema.Of(Owned(address.Schema.IfNone(StoreSchema.Empty), s_dialect), s_dialect, vector))
           let source = address.BusyTimeout.Fold(
               address.Path.Match(
                   Some: static path => new SqliteConnectionStringBuilder { DataSource = path.To(), ForeignKeys = true },
                   None: static () => new SqliteConnectionStringBuilder { DataSource = $"/{Guid.CreateVersion7():N}", Vfs = "memdb", ForeignKeys = true }),
               static (held, span) => new SqliteConnectionStringBuilder(held.ConnectionString) {
                   DefaultTimeout = int.Max(1, int.CreateSaturating(double.Ceiling(span.TotalSeconds))),
               }).ConnectionString
           let busyMs = address.BusyTimeout.Map(static span => int.CreateSaturating(double.Ceiling(span.TotalMilliseconds)))
           let reader = new SqliteConnectionStringBuilder(source) { Mode = SqliteOpenMode.ReadOnly }.ConnectionString
           let writerSource = new SqliteConnectionStringBuilder(source) { Pooling = false }.ConnectionString
           let json = address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()))
           from opened in (
               from writer in Connected(writerSource, schema.Vec0, busyMs).MapFail(s_dialect.MapFault)
               from interpreter in useAsync(IO.lift(() => new SqliteInterpreter(
                   now,
                   new SqliteDatabase(address, s_dialect, schema, json, writer, reader, busyMs),
                   None)))
               from prepared in interpreter.Opened(SqlAccess.Direct, None, interpreter.Prepared).MapFail(interpreter.Faulted)
               select interpreter).BracketFail()
           select (StoreInterpreter)opened;

    private IO<Unit> Prepared(DataConnection db)
        => from configured in (Seq("PRAGMA auto_vacuum = INCREMENTAL;")
                   + (Database.Address.Path.IsSome ? Seq("PRAGMA journal_mode = WAL;", "PRAGMA synchronous = NORMAL;") : []))
               .MapM(db.Executed)
           from optimized in db.Executed("PRAGMA optimize = 0x10002;").MapFail(Faulted)
               | @catch(DataReason.Contended.IsCauseOf, static _ => IO.pure(unit))
           from applied in Database.Schema.Reconcile(db, SchemaMode.ApplySafe).Map(static _ => unit)
               | @catch(DataReason.SchemaBlocked.IsCauseOf, static _ => IO.pure(unit))
           select unit;

    private static IO<SqliteConnection> Connected(string source, Option<string> vec0, Option<int> busyTimeoutMs)
        => (from connection in use(() => new SqliteConnection(source))
            from opened in IO.liftAsync(env => connection.OpenAsync(env.Token).ToUnit())
            from handle in IO.lift(Optional(connection.Handle)
                .Filter(static held => !held.IsClosed && !held.IsInvalid)
                .ToFin(Fault.Of(DataReason.Unavailable, typeof(SqliteConnection))))
            from timed in busyTimeoutMs.Traverse(ms => Timeout(handle, ms)).As()
            from extended in vec0.Traverse(module => Load(connection, handle, module)).As()
            select connection).BracketFail();

    private static IO<Unit> Timeout(sqlite3 handle, int milliseconds)
        => IO.lift(() => SqliteException.ThrowExceptionForRC(raw.sqlite3_busy_timeout(handle, milliseconds), handle));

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
        return connection.Bind(Run).Bracket();

        IO<T> Run(SqliteConnection open) {
            return (
                from transaction in isolation.Traverse(Begin).As()
                from db in use(IO.lift(() => new DataConnection(transaction
                    .Map(held => Database.Options.UseTransaction(Dialect.Provider, held))
                    .IfNone(() => Database.Options.UseConnection(Dialect.Provider, open, disposeConnection: false)))))
                from interrupt in use(env => env.Token.Register(() => Optional(open.Handle).Iter(raw.sqlite3_interrupt)))
                from result in body(db)
                from committed in transaction.Traverse(Commit).As()
                select result).Bracket();

            IO<SqliteTransaction> Begin(IsolationLevel level) => use(IO.lift(() => open.BeginTransaction(level, deferred: access is SqlAccess.Read)));
        }

        static IO<Unit> Commit(SqliteTransaction transaction) => IO.liftAsync(env => transaction.CommitAsync(env.Token).ToUnit());
    }

    private static Option<SqliteException> Unwrapped(Exception thrown)
        => thrown switch {
            SqliteException sqlite => Some(sqlite),
            _ => Optional(thrown.InnerException).Bind(Unwrapped),
        };

    // --- [SNAPSHOTS]

    internal Fin<IO<IO<Unit>>> Backup(FilePath destination, Option<Scope> scope) {
        StringComparison comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        return Fault.Unless(scope.IsNone, DataReason.Unsupported, (Operation: nameof(Backup), Scope: scope))
            .Bind(_ => Fault.Unless(
                !Database.Address.Path.Exists(live => string.Equals(live.To(), destination.To(), comparison)),
                DataReason.Invalid,
                (Operation: nameof(Backup), Destination: destination)))
            .Bind(_ => Session(SqlAccess.Read, Snapshot));

        IO<Unit> Snapshot(DataConnection db, Instant at)
            => from staged in IO.lift(FilePath.From($"{destination.To()}.{Guid.CreateVersion7(Instant.Max(at, NodaConstants.UnixEpoch).ToDateTimeOffset()):N}.tmp"))
               from published in IO.liftAsync(env => db.ExecuteAsync("VACUUM INTO @path", env.Token, new DataParameter("path", staged.To())))
                   .Bind(_ => FilePublication.Publish(staged, destination))
                   .Ensuring(IO.lift(() => File.Exists(staged)).Bind(exists => when(exists, IO.lift(() => File.Delete(staged)))))
               select published;
    }

    internal Fin<IO<IO<(int LogPages, int CheckpointedPages)>>> Checkpoint(SqliteCheckpoint mode, Option<Scope> scope) {
        return (Fault.Unless(Enum.IsDefined(mode), DataReason.Invalid, (typeof(SqliteAddress), mode)),
                Database.Address.Path.ToFin(Fault.Of(DataReason.Unsupported, (typeof(SqliteAddress), mode))),
                Optional(Database.Writer.Handle)
                    .Filter(static held => !held.IsClosed && !held.IsInvalid)
                    .ToFin(Fault.Of(DataReason.Unavailable, (typeof(SqliteAddress), mode))))
            .Apply(static (_, _, handle) => handle)
            .As()
            .Bind(Planned);

        Fin<IO<IO<(int LogPages, int CheckpointedPages)>>> Planned(sqlite3 handle)
            => Session(SqlAccess.Direct, (_, _) => IO.lift(() => {
                int code = raw.sqlite3_wal_checkpoint_v2(handle, Database.Writer.Database, (int)mode, out int log, out int moved);
                SqliteException.ThrowExceptionForRC(code, handle);
                return (LogPages: log, CheckpointedPages: moved);
            }), scope: scope);
    }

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

    private static IO<long[]> Sequences(DataConnection db, (string Sql, DataParameter[] Cells) statement)
        => IO.liftAsync(env => db.QueryToArrayAsync<long>(statement.Sql, env.Token, statement.Cells));

    protected override Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit)
        => from codec in Codec<TEvent>()
           from plan in Session(SqlAccess.Read, (db, _) => Read(db, codec, stream, tags, fromSequence, limit), Some(IsolationLevel.Serializable))
           select plan;

    private static IO<Seq<RecordedEvent<TEvent>>> Read<TEvent>(DataConnection db, StoreCodec<TEvent> codec, Option<StreamKey> stream, Seq<(string Kind, string Value)> tags,
        long fromSequence, Option<int> limit) where TEvent : class {
        string type = typeof(TEvent).ToString();
        IQueryable<EventRow> matching = stream.Fold(
            db.GetTable<EventRow>().Where(row => row.Sequence > fromSequence && row.Type == type),
            static (rows, key) => rows.Where(row => row.Stream == key));
        IQueryable<EventRow> ordered = tags.Fold(matching, (rows, tag) => rows.Where(row => db.GetTable<EventTagRow>()
                .Any(held => held.Sequence == row.Sequence && held.Kind == tag.Kind && held.Value == tag.Value)))
            .OrderBy(static row => row.Sequence);
        return IO.liftAsync(env => limit.Fold(ordered, static (rows, count) => rows.Take(count))
                .Select(row => new { Row = row, Tags = db.GetTable<EventTagRow>().Where(tag => tag.Sequence == row.Sequence).ToArray() })
                .ToArrayAsync(env.Token))
            .Map(static found => toSeq(found).Map(static held => (held.Row, held.Tags)))
            .Bind(found => IO.lift(found.Traverse(Decode).As()));

        Fin<RecordedEvent<TEvent>> Decode((EventRow Row, EventTagRow[] Tags) held)
            => codec.Decode(new EncodedBytes(CodecKind.Json, held.Row.Data))
                .Map(data => new RecordedEvent<TEvent>(
                    held.Row.Stream,
                    held.Row.Version,
                    held.Row.Sequence,
                    held.Row.At,
                    data,
                    toSeq(held.Tags).Map(static tag => (tag.Kind, tag.Value))));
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

    private Fin<StoreCodec<TEvent>> Codec<TEvent>()
        => Try.lift(() => StoreCodec.Json<TEvent>(Database.Json)).Run().MapFail(static error => Fault.Of(DataReason.Invalid, typeof(TEvent), inner: error));

    // --- [SEARCH]

    protected override Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit)
        => from search in (Database.Schema.Table(typeof(TRow)), filter.Traverse(held => held.Predicate(Mapping)).As())
               .Apply(static (table, predicate) => (table, predicate))
               .As()
           from plan in Searched<TRow, long>(
               mode,
               limit,
               search.table.RowId,
               search.table.Lexical.ToSeq().Bind(static index => index.Columns.Map(static entry => entry.Column)),
               (lexemes, depth) => Worded(search.table, lexemes, search.predicate, depth),
               (embedding, depth) => Embedded(search.table, embedding, search.predicate, depth))
           select plan;

    protected override Fin<IO<IO<Unit>>> RebuildIndex<TRow>()
        => from table in Database.Schema.Table(typeof(TRow))
           from indexed in Fault.Unless(table.Lexical.IsSome || table.Vector.IsSome, DataReason.Invalid, (Table: table.Name, Row: typeof(TRow)))
           from plan in Session(SqlAccess.Write, (db, _) => Rebuild(db, table), Some(IsolationLevel.Serializable))
           select plan;

    private static IO<Unit> Rebuild(DataConnection db, SqliteTable table) {
        return from words in table.Lexical.Traverse(Reindex).As()
               from vectors in table.Vector.ToSeq().Bind(vector => vector.Refill(table.Name, table.RowId)).MapM(db.Executed)
               select unit;

        IO<Unit> Reindex(SqliteLexical lexical) => IO.liftAsync(env => db.FTS5RebuildAsync(lexical.Rows(db), env.Token).ToUnit());
    }

    // --- [LEXICAL]

    private static Fin<Func<DataConnection, IO<Seq<(long Row, double Score)>>>> Worded<TRow>(SqliteTable table, Seq<(string Text, bool IsPhrase, bool IsExcluded)> lexemes,
        Option<Expression<Func<TRow, bool>>> predicate, int depth) where TRow : class
        => from index in table.Lexical.ToFin(Fault.Of(DataReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Lexical))))
           let match = string.Join(' ', lexemes
               .OrderBy(static lexeme => lexeme.IsExcluded)
               .Select(static lexeme => lexeme.IsExcluded ? $"NOT {lexeme.Text.Quoted()}" : lexeme.Text.Quoted()))
           select new Func<DataConnection, IO<Seq<(long Row, double Score)>>>(db => IO
               .liftAsync(env => predicate
                   .Map(test => db.GetTable<TRow>().Where(test).Select(row => Sql.TableField<TRow, long>(row, table.RowId)))
                   .Fold(
                       index.Rows(db).Where(row => Sql.Ext.SQLite().Match(row, match)),
                       static (matches, rows) => matches.Where(row => rows.Contains(row.RowId)))
                   .Select(row => new { row.RowId, Score = Sql.Expr<double>(index.Score, Sql.TableField<IndexRow, string>(row, index.Name)) })
                   .OrderByDescending(static hit => hit.Score)
                   .ThenBy(static hit => hit.RowId)
                   .Take(depth)
                   .ToArrayAsync(env.Token))
               .Map(static found => toSeq(found).Map(static hit => (hit.RowId, hit.Score))));

    // --- [VECTOR]

    private static Fin<Func<DataConnection, IO<Seq<(long Row, double Score)>>>> Embedded<TRow>(SqliteTable table, ReadOnlyMemory<float> embedding,
        Option<Expression<Func<TRow, bool>>> predicate, int depth) where TRow : class
        => from index in table.Vector.ToFin(Fault.Of(DataReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Vector))))
           from sized in Fault.Unless(embedding.Length == index.Dimensions, DataReason.Invalid, (Row: table.Descriptor.ObjectType, index.Dimensions, embedding.Length))
           let query = SqliteStorage.Bytes(embedding)
           select new Func<DataConnection, IO<Seq<(long Row, double Score)>>>(db => IO
               .liftAsync(env => predicate
                   .Match(
                       Some: test => Measured(db.GetTable<TRow>().Where(test), table.RowId, index, query, depth),
                       None: () => depth > 4096
                           ? Measured(db.GetTable<TRow>(), table.RowId, index, query, depth)
                           : db.GetTable<VectorRow>().TableName(index.Name)
                               .Where(row => Sql.Expr<bool>($"{row.Embedding} MATCH {query}") && row.K == depth)
                               .OrderBy(static row => row.Distance))
                   .Select(static row => new { row.RowId, row.Distance })
                   .ToArrayAsync(env.Token))
               .Map(found => toSeq(found).Map(hit => (hit.RowId, SearchIndex.Similarity(index.Metric, hit.Distance)))));

    private static IQueryable<VectorRow> Measured<TRow>(IQueryable<TRow> rows, string rowId, SqliteVector index, byte[] query, int depth) where TRow : class {
        string column = index.Column.ColumnName;
        string distance = $"vec_distance_{index.Distance}({{0}}, {{1}})";
        return rows
            .Where(row => Sql.TableField<TRow, byte[]?>(row, column) != null)
            .Select(row => new VectorRow(
                Sql.TableField<TRow, long>(row, rowId),
                Sql.TableField<TRow, byte[]>(row, column),
                Sql.Expr<double>(distance, Sql.TableField<TRow, byte[]>(row, column), query),
                depth))
            .OrderBy(static row => row.Distance)
            .ThenBy(static row => row.RowId)
            .Take(depth);
    }
}
