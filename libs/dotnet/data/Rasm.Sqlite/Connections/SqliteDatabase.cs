using System.Data;
using System.Data.Common;
using System.Runtime.CompilerServices;
using LinqToDB;
using LinqToDB.Data;
using Microsoft.Data.Sqlite;
using Microsoft.VisualStudio.Threading;
using Rasm.Sqlite.Schema;
using Rasm.Storage.Records;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Sqlite.Connections;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class SqliteDatabase(SqliteAddress address, SqlDialect dialect, SqliteSchema schema, SqliteConnection writer, sqlite3 writerHandle,
    string reader, int busyTimeoutMs) : System.IAsyncDisposable {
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
}
