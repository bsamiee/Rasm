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
using Rasm.Data.Documents;
using Rasm.Data.Records;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Data.Sqlite;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum SqliteAccess {
    Reader,
    Writer,
    ReadTransaction,
    WriteTransaction,
}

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

internal sealed class SqliteInterpreter(IO<Instant> now, SqliteDatabase database, Option<(DataConnection Db, Scope Scope)> ambient) : StoreInterpreter(now) {
    private static readonly HashMap<int, DataReason> s_reasons = toHashMap(Seq<(DataReason Reason, Seq<int> Codes)>(
            (DataReason.Unavailable, [raw.SQLITE_BUSY, raw.SQLITE_LOCKED, raw.SQLITE_IOERR, raw.SQLITE_FULL, raw.SQLITE_CANTOPEN]),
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
           from schema in IO.lift(() => SqliteSchema.Of(
               SqliteEvents.Owned(SqliteQueue.Owned(SqliteDocuments.Owned(address.Schema.IfNone(StoreSchema.Empty)))),
               SqliteNative.Vector.Value))
           let source = address.BusyTimeout.Fold(
               address.Path.Match(
                   Some: static path => new SqliteConnectionStringBuilder { DataSource = path.To() },
                   None: static () => new SqliteConnectionStringBuilder { DataSource = $"/{Guid.CreateVersion7():N}", Vfs = "memdb" }),
               static (held, timeout) => new SqliteConnectionStringBuilder(held.ConnectionString) { DefaultTimeout = int.Max(1, (int)double.Ceiling(timeout.TotalSeconds)) })
           from opened in (
               from writer in Opened(new SqliteConnectionStringBuilder(source.ConnectionString) { Pooling = false }.ConnectionString, schema.Vec0)
               from interpreter in useAsync(IO.lift(() => new SqliteInterpreter(now, new SqliteDatabase(
                   address,
                   SQLiteTools.GetDataProvider(SQLiteProvider.Microsoft),
                   new DataOptions().UseMappingSchema(schema.Mapping),
                   schema,
                   address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver())),
                   writer,
                   new Microsoft.VisualStudio.Threading.AsyncSemaphore(1),
                   new SqliteConnectionStringBuilder(source.ConnectionString) { Mode = SqliteOpenMode.ReadOnly }.ConnectionString), None)))
               from prepared in interpreter.Use(SqliteAccess.Writer, interpreter.Prepared)
               select interpreter).BracketFail()
           select (StoreInterpreter)opened;

    public override ValueTask DisposeAsync() => ambient.IsSome ? base.DisposeAsync() : Database.DisposeAsync();

    private IO<Unit> Prepared(DataConnection db, Instant at)
        => (Database.Address.BusyTimeout.Map(static timeout => string.Create(CultureInfo.InvariantCulture, $"PRAGMA busy_timeout = {(long)timeout.TotalMilliseconds};")).ToSeq()
                + Seq("PRAGMA auto_vacuum = INCREMENTAL;")
                + Database.Address.Path.Map(static _ => "PRAGMA journal_mode = WAL;").ToSeq())
            .MapM(db.Executed)
            .Bind(_ => db.Executed("PRAGMA optimize = 0x10002;") | @catch(IsBusy, static _ => IO.pure(unit)))
            .Bind(_ => Database.Schema.Reconcile(SchemaMode.ApplySafe)(db, at).Map(static _ => unit) | @catch(
                static error => error.Filter<Fault<DataReason>>().Head is Fault<DataReason> { Reason: var reason } && reason.Exists(static held => held == DataReason.SchemaBlocked),
                static _ => IO.pure(unit)));

    // --- [SCOPES]

    protected override Fin<Unit> Accepts(Scope scope) => Access(scope).Map(static _ => unit);

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => IO.lift(Access(scope)).Bind(access => Use(access, (db, at) => IO.lift(() => plan(new SqliteInterpreter(IO.pure(at), Database, Some((db, scope))))).Flatten().Flatten()));

    protected override Fin<IO<DataConnection>> Connection(Option<Scope> scope)
        => ambient.Match(
            Some: static held => IO.pure(held.Db),
            None: () => Opened(Database.Reader, Database.Schema.Vec0).Map(connection => new DataConnection(Database.Options.UseConnection(Database.Provider, connection, disposeConnection: true))));

    private static Fin<SqliteAccess> Access(Scope scope)
        => scope switch {
            Scope.ReadTransaction => SqliteAccess.ReadTransaction,
            Scope.WriteTransaction => SqliteAccess.WriteTransaction,
            Scope.Batch => Fault.Of(DataReason.Unsupported, (Engine: typeof(SqliteInterpreter), Scope: scope)),
        };

    // --- [SESSIONS]

    internal Fin<IO<IO<T>>> Run<T>(SqliteAccess access, Fin<Func<DataConnection, Instant, IO<T>>> body)
        => ambient.Match(
            Some: held => (access, held.Scope) switch {
                (SqliteAccess.ReadTransaction, Scope.ReadTransaction or Scope.WriteTransaction) or (SqliteAccess.WriteTransaction, Scope.WriteTransaction)
                    => body.Map(run => Faulted(access, Now.Bind(at => run(held.Db, at))).Map(static value => IO.pure(value))),
                (SqliteAccess.WriteTransaction, Scope.ReadTransaction)
                    or (SqliteAccess.Reader or SqliteAccess.Writer, Scope.ReadTransaction or Scope.WriteTransaction)
                    or (SqliteAccess.Reader or SqliteAccess.Writer or SqliteAccess.ReadTransaction or SqliteAccess.WriteTransaction, Scope.Batch)
                    => Fault.Of(DataReason.Unsupported, (Access: access, held.Scope)),
            },
            None: () => body.Map(run => Use(access, run).Map(static value => IO.pure(value))));

    private static IO<SqliteConnection> Opened(string source, Option<string> vec0)
        => use(() => new SqliteConnection(source))
            .Bind(connection => vec0
                .Traverse(module => IO.lift(() => connection.LoadExtension(module, "sqlite3_vec_init")))
                .As()
                .Bind(_ => IO.liftAsync(env => connection.OpenAsync(env.Token).ToUnit()))
                .Map(_ => connection))
            .BracketFail();

    private IO<T> Use<T>(SqliteAccess access, Func<DataConnection, Instant, IO<T>> body)
        => Faulted(access, (access switch {
            SqliteAccess.Reader or SqliteAccess.ReadTransaction => use(Opened(Database.Reader, Database.Schema.Vec0)),
            SqliteAccess.Writer or SqliteAccess.WriteTransaction => use(IO.liftAsync(env => Database.Gate.EnterAsync(env.Token))).Map(_ => Database.Writer),
        })
            .Bind(connection => (
                from transaction in access switch {
                    SqliteAccess.Reader or SqliteAccess.Writer => IO.pure(Option<SqliteTransaction>.None),
                    SqliteAccess.ReadTransaction or SqliteAccess.WriteTransaction
                        => use(IO.lift(() => connection.BeginTransaction(deferred: access is SqliteAccess.ReadTransaction))).Map(static open => Some(open)),
                }
                from db in use(IO.lift(() => new DataConnection(transaction
                    .Map(open => Database.Options.UseTransaction(Database.Provider, open))
                    .IfNone(() => Database.Options.UseConnection(Database.Provider, connection, disposeConnection: false)))))
                from interrupt in use(env => env.Token.Register(() => Optional(connection.Handle).Iter(raw.sqlite3_interrupt)))
                from at in Now
                from held in body(db, at)
                from committed in transaction.Traverse(static open => IO.liftAsync(env => open.CommitAsync(env.Token).ToUnit())).As()
                select held).Bracket())
            .Bracket());

    private static bool IsBusy(Error error)
        => (error.Exception || error.Inner.Bind(static cause => cause.Exception)).Exists(static thrown => thrown is SqliteException { SqliteErrorCode: raw.SQLITE_BUSY });

    private static IO<T> Faulted<T>(SqliteAccess access, IO<T> effect)
        => effect.MapFail(error => error.Exception.Exists(static thrown => thrown is SqliteException { SqliteErrorCode: raw.SQLITE_INTERRUPT })
            ? Errors.Cancelled
            : error.Exception.Bind(Reason).Map<Error>(reason => Fault.Of(reason, (Engine: typeof(SqliteInterpreter), Access: access), inner: error)).IfNone(error));

    private static Option<DataReason> Reason(Exception thrown)
        => thrown switch {
            SqliteException sqlite => s_reasons.Find(sqlite.SqliteExtendedErrorCode) || s_reasons.Find(sqlite.SqliteErrorCode),
            LinqToDB.Common.LinqToDBConvertException => DataReason.Corrupt,
            LinqToDBException => DataReason.Invalid,
            _ => None,
        };

    private static Fin<Func<DataConnection, Instant, IO<T>>> Lifted<T>(Fin<Func<DataConnection, IO<T>>> on)
        => on.Map(static Func<DataConnection, Instant, IO<T>> (run) => (db, _) => run(db));

    private static Fin<Func<DataConnection, Instant, IO<long>>> Each<TRow>(Seq<TRow> rows, Func<DataConnection, TRow, CancellationToken, Task<int>> write)
        => Fin.Succ((DataConnection db, Instant _) => rows.MapM(row => IO.liftAsync(env => write(db, row, env.Token))).Map(static counts => counts.Sum(static count => (long)count)));

    // --- [DOCUMENTS]

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => Run(SqliteAccess.ReadTransaction, SqliteDocuments.Get(collection, key));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Run(SqliteAccess.WriteTransaction, SqliteDocuments.Put(collection, key, content, version, when));

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => Run(SqliteAccess.WriteTransaction, SqliteDocuments.Delete(collection, key, when));

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Option<string> prefix, Option<int> limit)
        => Run(SqliteAccess.ReadTransaction, SqliteDocuments.List(collection, prefix, limit));

    // --- [VALUES]

    protected override Fin<IO<IO<Option<EncodedBytes>>>> GetValue(string keyspace, string key) => Run(SqliteAccess.ReadTransaction, SqliteDocuments.GetValue(keyspace, key));

    protected override Fin<IO<IO<Unit>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Run(SqliteAccess.WriteTransaction, SqliteDocuments.SetValue(keyspace, key, value, when, expiry));

    protected override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => Run(SqliteAccess.WriteTransaction, SqliteDocuments.RemoveValue(keyspace, key, when));

    protected override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Option<string> prefix, Option<int> limit)
        => Run(SqliteAccess.ReadTransaction, SqliteDocuments.ScanValues(keyspace, prefix, limit));

    // --- [ROWS]

    protected override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit, Option<Scope> scope)
        => Run(SqliteAccess.ReadTransaction, Lifted(SelectOn(Mapping, where, order, limit)));

    protected override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => Run(SqliteAccess.WriteTransaction, mode switch {
            WriteMode.Upsert or WriteMode.Merge => Each(rows, static (db, row, token) => db.GetTable<TRow>().UpsertAsync(row, token)),
            WriteMode.Update => Each(rows, static (db, row, token) => db.UpdateAsync(row, token: token)),
            WriteMode.Insert or WriteMode.BulkCopy or WriteMode.Delete => Lifted(WriteOn(mode, rows)),
        });

    protected override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => Run(SqliteAccess.WriteTransaction, Lifted(UpdateOn(Mapping, where, updates)));

    protected override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope) => Run(SqliteAccess.WriteTransaction, Lifted(DeleteOn(Mapping, where)));

    protected override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode) => Run(SqliteAccess.Writer, Fin.Succ(Database.Schema.Reconcile(mode)));

    // --- [EVENTS]

    protected override Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when, Seq<(string Kind, string Value)> tags)
        => Run(SqliteAccess.WriteTransaction, SqliteEvents.Append(Database.Json, stream, events, when, tags));

    protected override Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence, Option<int> limit)
        => Run(SqliteAccess.ReadTransaction, SqliteEvents.Read<TEvent>(Database.Json, stream, tags, fromSequence, limit));

    // --- [QUEUES]

    protected override Fin<IO<IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts, Option<NodaTime.Duration> delay,
        Option<string> dedupeKey) => Run(SqliteAccess.WriteTransaction, SqliteQueue.Enqueue(queue, partition, data, priority, maxAttempts, delay, dedupeKey));

    protected override Fin<IO<IO<Option<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, Option<string> partition)
        => Run(SqliteAccess.WriteTransaction, SqliteQueue.Lease(queue, worker, lease, partition));

    protected override Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => Run(SqliteAccess.WriteTransaction, SqliteQueue.UpdateLease(queue, id, token, action))
            .Map(static stage => stage | @catch(IsBusy, static _ => IO.pure(IO.pure(LeaseOutcome.Busy))));

    protected override Fin<IO<IO<bool>>> Release(string queue, WorkId id, ReleaseAction action) => Run(SqliteAccess.WriteTransaction, SqliteQueue.Release(queue, id, action));

    protected override Fin<IO<IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, Option<WorkId> id, Option<WorkStatus> status, Option<NodaTime.Duration> staleAfter)
        => Run(SqliteAccess.ReadTransaction, SqliteQueue.Inspect(queue, id, status, staleAfter));

    // --- [SEARCH]

    protected override Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit)
        => Run(SqliteAccess.ReadTransaction, Database.Schema.Table(typeof(TRow)).Bind(table => SqliteSearch.Query(table, Mapping, mode, filter, limit)));

    protected override Fin<IO<IO<Unit>>> RebuildIndex<TRow>() => Run(SqliteAccess.WriteTransaction, Database.Schema.Table(typeof(TRow)).Bind(SqliteSearch.Rebuild));
}
