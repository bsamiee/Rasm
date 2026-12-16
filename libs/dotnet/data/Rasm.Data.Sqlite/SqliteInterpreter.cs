using System.Data;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.SQLite;
using LinqToDB.Mapping;
using Microsoft.Data.Sqlite;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Data.Sqlite;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record SqliteDatabase(SqliteAddress Address, IDataProvider Provider, DataOptions Options, SqliteSchema Schema, JsonSerializerOptions Json, SqliteConnection Writer,
    Microsoft.VisualStudio.Threading.AsyncSemaphore Gate, string Reader) : IAsyncDisposable {
    public ValueTask DisposeAsync()
        => new((
                from entered in use(IO.liftAsync(env => Gate.EnterAsync(env.Token)))
                from db in useAsync(IO.lift(() => new DataConnection(Options.UseConnection(Provider, Writer, disposeConnection: true))))
                from readers in use(() => new SqliteConnection(Reader))
                from cleared in IO.lift(() => SqliteConnection.ClearPool(readers))
                from optimized in db.Executed("PRAGMA optimize;")
                select optimized)
            .Bracket()
            .Ensuring(IO.lift(Gate.Dispose))
            .RunSafeAsync()
            .AsTask());
}

internal sealed class SqliteInterpreter(IO<Instant> now, SqliteDatabase database, Option<(DataConnection Db, Scope Scope)> ambient) : SqlInterpreter(now, database, ambient) {
    private static readonly HashMap<int, DataReason> s_reasons = toHashMap(Seq<(DataReason Reason, Seq<int> Codes)>(
            (DataReason.Contended, [raw.SQLITE_BUSY, raw.SQLITE_LOCKED]),
            (DataReason.Unavailable, [raw.SQLITE_IOERR, raw.SQLITE_FULL, raw.SQLITE_CANTOPEN]),
            (DataReason.Taken, [raw.SQLITE_CONSTRAINT_UNIQUE, raw.SQLITE_CONSTRAINT_PRIMARYKEY]),
            (DataReason.Invalid, [raw.SQLITE_CONSTRAINT, raw.SQLITE_TOOBIG, raw.SQLITE_MISMATCH, raw.SQLITE_RANGE]),
            (DataReason.Corrupt, [raw.SQLITE_CORRUPT, raw.SQLITE_NOTADB]),
            (DataReason.AccessDenied, [raw.SQLITE_PERM, raw.SQLITE_READONLY, raw.SQLITE_AUTH]))
        .Bind(static row => row.Codes.Map(code => (code, row.Reason))));

    // --- [LIFECYCLE]

    internal SqliteDatabase Database { get; } = database;

    protected override MappingSchema Mapping => Database.Schema.Mapping;

    internal static IO<StoreInterpreter> Open(SqliteAddress address, IO<Instant> now)
        => from loaded in IO.lift(static () => SqliteNative.Provider.Value)
           from schema in IO.lift(() => SqliteSchema.Of(SqliteEvents.Owned(Owned(address.Schema.IfNone(StoreSchema.Empty), prefix: "_")), SqliteNative.Vector.Value))
           let source = address.BusyTimeout.Fold(
               address.Path.Match(
                   Some: static path => new SqliteConnectionStringBuilder { DataSource = path.To() },
                   None: static () => new SqliteConnectionStringBuilder { DataSource = $"/{Guid.CreateVersion7():N}", Vfs = "memdb" }),
               static (held, timeout) => new SqliteConnectionStringBuilder(held.ConnectionString) { DefaultTimeout = int.Max(1, (int)double.Ceiling(timeout.TotalSeconds)) })
           from opened in (
               from writer in Connected(new SqliteConnectionStringBuilder(source.ConnectionString) { Pooling = false }.ConnectionString, schema.Vec0)
               from interpreter in useAsync(IO.lift(() => new SqliteInterpreter(now, new SqliteDatabase(
                   address,
                   SQLiteTools.GetDataProvider(SQLiteProvider.Microsoft),
                   new DataOptions().UseMappingSchema(schema.Mapping),
                   schema,
                   address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver())),
                   writer,
                   new Microsoft.VisualStudio.Threading.AsyncSemaphore(1),
                   new SqliteConnectionStringBuilder(source.ConnectionString) { Mode = SqliteOpenMode.ReadOnly }.ConnectionString), None)))
               from prepared in interpreter.Opened(SqlAccess.Direct, None, interpreter.Prepared).MapFail(interpreter.Faulted)
               select interpreter).BracketFail()
           select (StoreInterpreter)opened;

    private IO<Unit> Prepared(DataConnection db)
        => (Database.Address.BusyTimeout.Map(static timeout => string.Create(CultureInfo.InvariantCulture, $"PRAGMA busy_timeout = {(long)timeout.TotalMilliseconds};")).ToSeq()
                + Seq("PRAGMA auto_vacuum = INCREMENTAL;")
                + Database.Address.Path.Map(static _ => "PRAGMA journal_mode = WAL;").ToSeq())
            .MapM(db.Executed)
            .Bind(_ => db.Executed("PRAGMA optimize = 0x10002;").MapFail(Faulted) | @catch(DataReason.Contended.IsCauseOf, static _ => IO.pure(unit)))
            .Bind(_ => Database.Schema.Reconcile(db, SchemaMode.ApplySafe).Map(static _ => unit) | @catch(DataReason.SchemaBlocked.IsCauseOf, static _ => IO.pure(unit)));

    private static IO<SqliteConnection> Connected(string source, Option<string> vec0)
        => use(() => new SqliteConnection(source))
            .Bind(connection => vec0
                .Traverse(module => IO.lift(() => connection.LoadExtension(module, "sqlite3_vec_init")))
                .As()
                .Bind(_ => IO.liftAsync(env => connection.OpenAsync(env.Token).ToUnit()))
                .Map(_ => connection))
            .BracketFail();

    // --- [SESSIONS]

    protected override StoreInterpreter Joined(IO<Instant> now, DataConnection db, Scope scope) => new SqliteInterpreter(now, Database, Some((db, scope)));

    protected override IO<T> Opened<T>(SqlAccess access, Option<IsolationLevel> isolation, Func<DataConnection, IO<T>> body)
        => (access switch {
            SqlAccess.Read => use(Connected(Database.Reader, Database.Schema.Vec0)),
            SqlAccess.Write or SqlAccess.Direct => use(IO.liftAsync(env => Database.Gate.EnterAsync(env.Token))).Map(_ => Database.Writer),
        })
            .Bind(connection => (
                from transaction in isolation.Traverse(_ => use(IO.lift(() => connection.BeginTransaction(deferred: access is SqlAccess.Read)))).As()
                from db in use(IO.lift(() => new DataConnection(transaction
                    .Map(open => Database.Options.UseTransaction(Database.Provider, open))
                    .IfNone(() => Database.Options.UseConnection(Database.Provider, connection, disposeConnection: false)))))
                from interrupt in use(env => env.Token.Register(() => Optional(connection.Handle).Iter(raw.sqlite3_interrupt)))
                from held in body(db)
                from committed in transaction.Traverse(static open => IO.liftAsync(env => open.CommitAsync(env.Token).ToUnit())).As()
                select held).Bracket())
            .Bracket();

    protected override Error Faulted(Error error)
        => error.Exception.Exists(static thrown => thrown is SqliteException { SqliteErrorCode: raw.SQLITE_INTERRUPT })
            ? Errors.Cancelled
            : error.Exception
                .Bind(static thrown => thrown switch {
                    SqliteException sqlite => s_reasons.Find(sqlite.SqliteExtendedErrorCode) || s_reasons.Find(sqlite.SqliteErrorCode),
                    LinqToDB.Common.LinqToDBConvertException => DataReason.Corrupt,
                    LinqToDBException => DataReason.Invalid,
                    _ => Option<DataReason>.None,
                })
                .Map<Error>(reason => Fault.Of(reason, typeof(SqliteInterpreter), inner: error))
                .IfNone(error);

    // --- [SCHEMA]

    protected override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode) => Session(SqlAccess.Direct, (db, _) => Database.Schema.Reconcile(db, mode));

    protected override Fin<IO<IO<Seq<MaintenanceStep>>>> Maintain(MaintenanceMode mode, Retention retention)
        => Fault
            .Unless(retention.SilentSubscribers.IsNone, DataReason.Unsupported, (Engine: typeof(SqliteInterpreter), retention.SilentSubscribers))
            .Bind(_ => Session(SqlAccess.Write, (db, at) =>
                from cleared in Cleared<long>(db, at, "rowid", mode, retention)
                from merged in Database.Schema.Merged(db, mode)
                from freed in IO.liftAsync(env => db.ExecuteAsync<long>("SELECT freelist_count FROM pragma_freelist_count", env.Token))
                from settled in when(mode is MaintenanceMode.Apply, db.Executed("PRAGMA incremental_vacuum; PRAGMA optimize;"))
                from found in Database.Schema.Damaged(db)
                select cleared + merged + Emptied("freelist", freed) + found));

    // --- [EVENTS]

    protected override Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when, Seq<(string Kind, string Value)> tags)
        => SqliteEvents.Append(Database.Json, stream, events, when, tags).Bind(body => Session(SqlAccess.Write, body, Some(IsolationLevel.Serializable)));

    protected override Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence, Option<int> limit)
        => SqliteEvents.Read<TEvent>(Database.Json, stream, tags, fromSequence, limit).Bind(body => Session(SqlAccess.Read, (db, _) => body(db), Some(IsolationLevel.Serializable)));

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
                (query, depth) => SqliteSearch.Worded(search.table, query, search.predicate, depth),
                (embedding, depth) => SqliteSearch.Embedded(search.table, embedding, search.predicate, depth)));

    protected override Fin<IO<IO<Unit>>> RebuildIndex<TRow>()
        => Database.Schema
            .Table(typeof(TRow))
            .Bind(static table => Fault.Unless(!table.Refills.IsEmpty, DataReason.Invalid, (Table: table.Name, Row: typeof(TRow))).Map(_ => table.Refills))
            .Bind(refills => Session(
                SqlAccess.Write,
                (db, _) => refills.MapM(refill => db.Executed(refill.Sql)).Map(static _ => unit),
                Some(IsolationLevel.Serializable)));
}
