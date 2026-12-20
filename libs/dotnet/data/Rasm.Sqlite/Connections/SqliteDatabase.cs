using System.Text.Json;
using LinqToDB;
using Microsoft.Data.Sqlite;
using Microsoft.VisualStudio.Threading;
using Rasm.Sqlite.Schema;
using Rasm.Storage.Records;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Sqlite.Connections;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record SqliteDatabase(SqliteAddress Address, SqlDialect Dialect, SqliteSchema Schema, JsonSerializerOptions Json, SqliteConnection Writer,
    string Reader, int BusyTimeoutMs) : System.IAsyncDisposable {
    internal AsyncSemaphore WriterGate { get; } = new(1);

    internal AsyncSemaphore ReaderGate { get; } = new(Address.MaxReaders);

    internal DataOptions Options { get; } = new DataOptions().UseMappingSchema(Schema.Mapping)
        .UseBulkCopyMaxParametersForBatch(raw.sqlite3_limit(Writer.Handle, raw.SQLITE_LIMIT_VARIABLE_NUMBER, -1));

    internal static Fin<sqlite3> Handle(SqliteConnection connection)
        => Optional(connection.Handle).Filter(static held => !held.IsClosed && !held.IsInvalid)
            .ToFin(Fault.Of(StorageReason.Unavailable, typeof(SqliteConnection)));

    internal static IO<T> Enter<T>(AsyncSemaphore gate, IO<T> scoped)
        => IO.liftAsync(env => gate.EnterAsync(env.Token)).Using(_ => scoped, static lease => IO.lift(lease.Dispose));

    public ValueTask DisposeAsync() {
        IO<Unit> optimize = IO.lift(Writer.CreateCommand).Using(command => IO.lift(() => {
            command.CommandText = "PRAGMA optimize;";
            _ = command.ExecuteNonQuery();
        }).MapFail(Dialect.MapFault) | @catch(StorageReason.Contended.IsCauseOf, static _ => unitIO));
        IO<Unit> shutdown = Enter(WriterGate, optimize.Ensuring(IO.liftVAsync(() => Writer.DisposeAsync().ToUnit())))
            .Ensuring(when(Address.PoolReaders, IO.lift(() => new SqliteConnection(Reader))
                .Using(static connection => IO.lift(() => SqliteConnection.ClearPool(connection)))).As())
            .Ensuring(IO.lift(WriterGate.Dispose))
            .Ensuring(IO.lift(ReaderGate.Dispose));
        return new(SqliteInterpreter.OffUi(shutdown).RunAsync().AsTask());
    }
}

internal sealed class SqliteInterrupt : IDisposable {
    private readonly Option<sqlite3> _handle;
    private readonly CancellationTokenRegistration _registration;

    internal SqliteInterrupt(SqliteConnection connection, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        _handle = token.CanBeCanceled ? SqliteDatabase.Handle(connection).ToOption() : None;
        _registration = _handle.Map(handle => Register(handle, token)).IfNone(default(CancellationTokenRegistration));
    }

    public void Dispose() {
        _registration.Dispose();
        _handle.Filter(static handle => !handle.IsClosed && !handle.IsInvalid)
            .Iter(static handle => raw.sqlite3_progress_handler(handle, 0, func: null, v: null));
    }

    private static CancellationTokenRegistration Register(sqlite3 handle, CancellationToken token) {
        raw.sqlite3_progress_handler(handle, 1_000, static state => state is CancellationToken cancel && cancel.IsCancellationRequested ? 1 : 0, token);
        return token.UnsafeRegister(static state => Optional(state)
            .Filter(static held => held is sqlite3 { IsClosed: false, IsInvalid: false })
            .Iter(static held => raw.sqlite3_interrupt((sqlite3)held)), handle);
    }
}
