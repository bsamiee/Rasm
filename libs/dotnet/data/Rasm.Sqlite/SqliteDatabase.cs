using System.Data;
using System.Data.Common;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using LinqToDB;
using LinqToDB.Data;
using Microsoft.Data.Sqlite;
using Microsoft.VisualStudio.Threading;
using Rasm.Sqlite.Schema;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Sqlite;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class SqliteDatabase(SqliteAddress address, SqlDialect dialect, SqliteSchema schema, SqliteConnection writer, sqlite3 writerHandle,
    string reader, int busyTimeoutMs) : System.IAsyncDisposable {
    private sealed class SqliteInterrupt(sqlite3 handle) {
        private CancellationTokenRegistration _registration;

        internal CancellationToken Token { get; private set; }

        internal void Arm(CancellationToken token) {
            Token = token;
            raw.sqlite3_progress_handler(handle, 1_000, static state => state is CancellationToken cancel && cancel.IsCancellationRequested ? 1 : 0, token);
            _registration = token.UnsafeRegister(static state => raw.sqlite3_interrupt((sqlite3)state!), handle);
        }

        internal void Disarm() {
            _registration.Dispose();
            raw.sqlite3_progress_handler(handle, 0, func: null, v: null);
        }
    }

    private static readonly ConditionalWeakTable<sqlite3, string> s_extensions = [];
    private readonly AsyncSemaphore _writer = new(1);
    private readonly AsyncSemaphore _readers = new(address.MaxReaders);
    private readonly Lock _admission = new();
    private readonly AsyncManualResetEvent _drained = new();
    private readonly SqliteInterrupt _writeInterrupt = new(writerHandle);
    private Task? _closing;
    private int _active;
    private Error? _savepointFailure;

    internal SqliteAddress Address => address;
    internal SqliteSchema Schema => schema;
    internal int BusyTimeoutMs => busyTimeoutMs;

    private DataOptions Options { get; } = new DataOptions().UseMappingSchema(schema.Mapping)
        .UseBulkCopyMaxParametersForBatch(raw.sqlite3_limit(writerHandle, raw.SQLITE_LIMIT_VARIABLE_NUMBER, -1));

    internal static Fin<sqlite3> Handle(SqliteConnection connection)
        => Optional(connection.Handle).Filter(static held => !held.IsClosed && !held.IsInvalid)
            .ToFin(Fault.Of(StorageReason.Unavailable, typeof(SqliteConnection)));

    internal Fin<Unit> Active(sqlite3 handle)
        => ReferenceEquals(handle, writerHandle) && _savepointFailure is Error failure
            ? failure
            : Fault.Unless(raw.sqlite3_get_autocommit(handle) is 0, StorageReason.Conflict, typeof(SqliteTransaction));

    internal static IO<T> OffUi<T>(IO<T> work)
        => IO.liftVAsync(env => SynchronizationContext.Current is null
            ? work.RunAsync(env)
            : new ValueTask<T>(Task.Run(() => work.RunAsync(env).AsTask(), env.Token)));

    internal static IO<SqliteConnection> Connect(string source, Option<string> vector, int busyTimeout)
        => IO.lift(() => new SqliteConnection(source)).Transferring(connection =>
            from opened in IO.lift(connection.Open)
            from handle in IO.lift(Handle(connection))
            from configured in IO.lift(() => {
                SqliteException.ThrowExceptionForRC(raw.sqlite3_busy_timeout(handle, busyTimeout), handle);
                vector.Iter(module => ignore(s_extensions.GetValue(handle, _ => {
                    SqliteNative.LoadVector(connection, module);
                    return module;
                })));
            })
            select connection);

    internal IO<T> Session<T>(SqlAccess access, Option<IsolationLevel> isolation, Func<DataConnection, IO<T>> work, bool suspendForeignKeys = false)
        => OffUi(IO.lift(Admit)
            .Using(_ => IO.liftAsync(env => (access is SqlAccess.Read ? _readers : _writer).EnterAsync(env.Token))
                .Using(_ => access is SqlAccess.Read
                    ? Connect(reader, schema.Vec0, busyTimeoutMs).Using(connection => Transact(connection, access, isolation, work))
                    : Transact(writer, access, isolation, work, suspendForeignKeys), static permit => IO.lift(permit.Dispose)),
                _ => IO.lift(Depart)));

    private int Admit() {
        lock (_admission)
            return _closing is null ? ++_active : throw Errors.Closed.ToException();
    }

    private void Depart() {
        lock (_admission)
            if (--_active is 0 && _closing is not null)
                _drained.Set();
    }

    private IO<T> Transact<T>(SqliteConnection connection, SqlAccess access, Option<IsolationLevel> isolation, Func<DataConnection, IO<T>> work, bool suspendForeignKeys = false) {
        return IO.lift(Handle(connection)).Bind(handle => IO.liftVAsync(env => TransactAsync(handle, env)));

        async ValueTask<T> TransactAsync(sqlite3 handle, EnvIO env) {
            bool writing = access is SqlAccess.Write;
            using EnvIO settlement = EnvIO.New(env.Resources, CancellationToken.None, env.Source, env.SyncContext);
            Fin<Option<int>> foreignKeys = Try.lift(() => suspendForeignKeys ? Some(ForeignKeys(handle, -1)) : None).Run();
            SqliteInterrupt interrupt = access is SqlAccess.Read ? new SqliteInterrupt(handle) : _writeInterrupt;
            Fin<SqliteTransaction?> opened;
            Fin<T> body;
            try {
                interrupt.Arm(env.Token);
                opened = foreignKeys.Bind(saved => Try.lift(() => {
                    saved.Iter(_ => ignore(ForeignKeys(handle, 0)));
                    return (isolation || Some(IsolationLevel.Serializable).Filter(_ => writing))
                        .Match<SqliteTransaction?>(Some: level => connection.BeginTransaction(level, deferred: access is SqlAccess.Read), None: static () => null);
                }).Run());
                body = await opened.Match(Succ: active => RunAsync(active), Fail: cause => ValueTask.FromResult<Fin<T>>(cause)).ConfigureAwait(false);
            } finally {
                interrupt.Disarm();
            }

            SqliteTransaction? transaction = opened.IfFail(static _ => null);
            (WriteDisposition disposition, Fin<T> outcome) = transaction is null
                ? (WriteDisposition.NotStarted, body)
                : body.Match(
                    Succ: value => (env.Token.IsCancellationRequested, writing ? _savepointFailure : null, raw.sqlite3_get_autocommit(handle)) switch {
                        (true, _, _) => (WriteDisposition.RolledBack, Errors.Cancelled),
                        (_, Error failed, _) => (WriteDisposition.RolledBack, failed),
                        (_, _, not 0) => (WriteDisposition.RolledBack, Errors.Closed),
                        _ => Commit(transaction, value),
                    },
                    Fail: _ => (WriteDisposition.RolledBack, body));
            if (writing)
                _savepointFailure = null;

            Fin<Unit> released = (Try.lift(() => {
                transaction?.Dispose();
                return unit;
            }).Run(),
                Try.lift(() => {
                    foreignKeys.IfFail(static _ => None).Iter(saved => ignore(ForeignKeys(handle, saved)));
                    return unit;
                }).Run()).Apply(static (_, _) => unit).As();
            return (outcome, released).Apply(static (value, _) => value).As().Match(
                Succ: value => writing && disposition is WriteDisposition.Committed && env.Token.IsCancellationRequested
                    ? throw new StorageFailure(disposition, value, Errors.Cancelled).ToException()
                    : value,
                Fail: error => {
                    Error cause = dialect.MapFault(error);
                    if (StorageReason.IsCancelled(cause))
                        env.Token.ThrowIfCancellationRequested();

                    WriteDisposition settled = released.IsFail && disposition is WriteDisposition.RolledBack ? WriteDisposition.Unknown : disposition;
                    object? evidence = disposition is WriteDisposition.Committed
                        ? outcome.Match<object?>(Succ: static value => value, Fail: static _ => null)
                        : null;
                    throw (writing ? new StorageFailure(settled, evidence, cause) : cause).ToException();
                });

            ValueTask<Fin<T>> RunAsync(SqliteTransaction? active) {
                DataOptions options = active is null
                    ? Options.UseConnection(dialect.Provider, connection, disposeConnection: false)
                    : Options.UseTransaction(dialect.Provider, active);
                return IO.liftVAsync(() => IO.lift(() => new DataConnection(options)).Using(work).RunAsync(env))
                    .Try().runFin.As().RunAsync(settlement);
            }

            (WriteDisposition, Fin<T>) Commit(SqliteTransaction active, T value) {
                Fin<T> result = Try.lift(() => {
                    active.Commit();
                    return value;
                }).Run();
                return (result.IsSucc ? WriteDisposition.Committed :
                    raw.sqlite3_get_autocommit(handle) is 0 ? WriteDisposition.RolledBack : WriteDisposition.Unknown, result);
            }
        }
    }

    private static int ForeignKeys(sqlite3 handle, int mode) {
        SqliteException.ThrowExceptionForRC(raw.sqlite3_db_config(handle, raw.SQLITE_DBCONFIG_ENABLE_FKEY, mode, out int current), handle);
        return current;
    }

    internal IO<T> Savepoint<T>(DataConnection db, DbTransaction transaction, Func<IO<T>> work)
        => IO.lift(() => {
            string name = nameof(Savepoint) + Guid.NewGuid().ToString("N");
            transaction.Save(name);
            return name;
        }).Using(_ => work(), (name, result) => IO.lift(() => (SqliteConnection)db.OpenDbConnection())
            .Bind(connection => IO.lift(Handle(connection)))
            .Bind(handle => IO.lift(() => SettleSavepoint(handle, transaction, name, result.IsFail))));

    private void SettleSavepoint(sqlite3 handle, DbTransaction transaction, string name, bool failed) {
        if (raw.sqlite3_get_autocommit(handle) is not 0)
            return;

        CancellationToken token = _writeInterrupt.Token;
        _writeInterrupt.Disarm();
        try {
            Fin<Unit> released = Try.lift(() => {
                if (failed)
                    transaction.Rollback(name);

                transaction.Release(name);
                return unit;
            }).Run();
            if (released is Fin<Unit>.Fail(var failure)) {
                _savepointFailure = dialect.MapFault(failure);
                throw Try.lift(() => {
                    transaction.Rollback();
                    return unit;
                }).Run().Match(Succ: _ => failure, Fail: rollback => failure + rollback).ToException();
            }
        } finally {
            if (!token.IsCancellationRequested)
                _writeInterrupt.Arm(token);
        }
    }

    public ValueTask DisposeAsync() {
        lock (_admission) {
            _closing ??= Task.Run(ClosedAsync, CancellationToken.None);
            if (_active is 0)
                _drained.Set();

            return new(_closing);
        }

        async Task ClosedAsync() {
            await _drained.WaitAsync(CancellationToken.None).ConfigureAwait(false);
            IO<Unit> optimize = IO.lift(writer.CreateCommand).Using(command => IO.lift(() => {
                command.CommandText = "PRAGMA optimize;";
                _ = command.ExecuteNonQuery();
            })).MapFail(dialect.MapFault) | @catch(StorageReason.Contended.IsCauseOf, static _ => unitIO);
            await optimize.Ensuring(IO.liftVAsync(() => writer.DisposeAsync().ToUnit()))
                .Ensuring(when(address.Path.IsNone && address.PoolReaders, IO.lift(() => new SqliteConnection(reader))
                    .Using(static connection => IO.lift(() => SqliteConnection.ClearPool(connection)))).As())
                .Ensuring(IO.lift(_writer.Dispose)).Ensuring(IO.lift(_readers.Dispose)).RunAsync(CancellationToken.None).ConfigureAwait(false);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SqliteNative {
    private sealed class Exports(nint handle) : IGetFunctionPointer {
        public nint GetFunctionPointer(string name) => System.Runtime.InteropServices.NativeLibrary.TryGetExport(handle, name, out nint address) ? address : 0;
    }

    private const string ProviderName = "e_sqlite3";
    private const string VectorEntry = "sqlite3_vec_init";

    internal static Lazy<Fin<Unit>> Provider { get; } = new(static () => {
        Assembly assembly = typeof(SqliteNative).Assembly;
        Fin<string> library = OperatingSystem.IsWindows()
            ? toSeq(assembly.GetCustomAttributes<AssemblyMetadataAttribute>())
                .Find(static attribute => attribute.Key is "SqliteWindowsLibrary")
                .Bind(static attribute => Optional(attribute.Value))
                .Filter(static name => name.Length > 0)
                .ToFin(Fault.Of(StorageReason.Unavailable, "SqliteWindowsLibrary"))
            : ProviderName;
        return library.Bind(name => Try.lift(() => {
            SQLite3Provider_dynamic_cdecl.Setup(ProviderName, new Exports(System.Runtime.InteropServices.NativeLibrary.Load(name, assembly, searchPath: null)));
            raw.SetProvider(new SQLite3Provider_dynamic_cdecl());
            raw.FreezeProvider();
            return unit;
        }).Run().MapFail(error => Fault.Of(StorageReason.Unavailable, name, inner: error)));
    });

    internal static Option<string> Vector(SqliteConnection connection) {
        (string system, string suffix) = OperatingSystem.IsWindows() ? ("win", "dll") : OperatingSystem.IsMacOS() ? ("osx", "dylib") : ("linux", "so");
        string module = $"vec0.{suffix}";
        string runtime = RuntimeInformation.RuntimeIdentifier;
        string portable = system + "-" + runtime[(runtime.LastIndexOf('-') + 1)..];
        return Seq(Optional(Path.GetDirectoryName(typeof(SqliteNative).Assembly.Location)).IfNone(AppContext.BaseDirectory), AppContext.BaseDirectory)
            .Distinct()
            .Bind(root => Seq(runtime, portable).Distinct().Map(rid => Path.Join(root, "runtimes", rid, "native", module)).Add(Path.Join(root, module)))
            .Find(path => File.Exists(path) && Try.lift(() => {
                connection.LoadExtension(path, VectorEntry);
                return unit;
            }).Run().IsSucc);
    }

    internal static void LoadVector(SqliteConnection connection, string path) => connection.LoadExtension(path, VectorEntry);
}

internal static class SqliteBackup {
    internal static IO<Unit> Copy(SqliteConnection source, FilePath staged, FilePath destination, int pagesPerStep, int busyBudgetMs, TimeProvider clock)
        => from handle in IO.lift(SqliteDatabase.Handle(source))
           from copied in Destination(staged).Using(connection => CopyTo(connection, handle, source.Database, pagesPerStep, busyBudgetMs, clock))
           from distinct in Distinct(handle, source.Database, destination)
           select distinct;

    private static IO<SqliteConnection> Destination(FilePath staged)
        => IO.lift(() => new SqliteConnection(new SqliteConnectionStringBuilder {
            DataSource = staged.To(), Mode = SqliteOpenMode.ReadWriteCreate, Pooling = false,
        }.ConnectionString));

    private static IO<Unit> CopyTo(SqliteConnection destination, sqlite3 source, string database, int pagesPerStep, int busyBudgetMs, TimeProvider clock)
        => from opened in IO.lift(destination.Open)
           from target in IO.lift(SqliteDatabase.Handle(destination))
           from backedUp in IO.lift(() => Start(target, destination.Database, source, database))
               .Using(operation => Stepped(operation, target, pagesPerStep, busyBudgetMs, clock), static operation => IO.lift(operation.Dispose))
           select backedUp;

    private static IO<Unit> Distinct(sqlite3 source, string database, FilePath destination)
        => from filename in IO.lift(() => Optional(raw.sqlite3_db_filename(source, database).utf8_to_string()).Filter(static path => path.Length > 0))
           from target in FilePublication.Identity(destination, follow: true)
           from aliases in filename.ToSeq().Bind(static path => Seq(path, path + "-wal"))
               .MapM(path => IO.lift(FilePath.From(path)).Bind(static file => FilePublication.Identity(file, follow: true)))
           from distinct in IO.lift(Fault.Unless(target.IsNone || !aliases.Exists(alias => alias == target), StorageReason.Invalid, destination))
           select distinct;

    private static sqlite3_backup Start(sqlite3 target, string destination, sqlite3 source, string database)
        => raw.sqlite3_backup_init(target, destination, source, database) switch {
            { IsInvalid: false } backup => backup,
            _ => throw new SqliteException(raw.sqlite3_errmsg(target).utf8_to_string(), raw.sqlite3_errcode(target), raw.sqlite3_extended_errcode(target)),
        };

    private static IO<Unit> Stepped(sqlite3_backup backup, sqlite3 target, int pagesPerStep, int busyBudgetMs, TimeProvider clock)
        => +Monad.recur(Option<long>.None, waited => IO.lift(() => raw.sqlite3_backup_step(backup, pagesPerStep)).Bind(code => code switch {
            raw.SQLITE_DONE => IO.lift(() => SqliteException.ThrowExceptionForRC(raw.sqlite3_backup_finish(backup), target))
                .Map(static _ => Next.Done<Option<long>, Unit>(unit)),
            raw.SQLITE_OK => IO.pure(Next.Loop<Option<long>, Unit>(None)),
            raw.SQLITE_BUSY or raw.SQLITE_LOCKED => IO.lift(() => waited.IfNone(clock.GetTimestamp)).Bind(start => {
                double remaining = busyBudgetMs - clock.GetElapsedTime(start).TotalMilliseconds;
                return remaining > 0
                    ? IO.liftAsync(env => Task.Delay(TimeSpan.FromMilliseconds(double.Min(50, remaining)), clock, env.Token).ToUnit())
                        .Map(_ => Next.Loop<Option<long>, Unit>(Some(start)))
                    : Failed(target, code);
            }),
            _ => Failed(target, code),
        }));

    private static IO<Next<Option<long>, Unit>> Failed(sqlite3 target, int code)
        => IO.lift(() => SqliteException.ThrowExceptionForRC(code, target)).Map(static _ => Next.Done<Option<long>, Unit>(unit));
}
