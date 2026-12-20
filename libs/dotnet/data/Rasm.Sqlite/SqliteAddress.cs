using System.Data;
using System.Text.Json;
using LinqToDB.Data;
using Microsoft.Data.Sqlite;
using NodaTime;
using Rasm.Sqlite.Connections;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using SQLitePCL;

namespace Rasm.Sqlite;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SqliteCheckpoint {
    Noop = -1,
    Passive = raw.SQLITE_CHECKPOINT_PASSIVE,
    Full = raw.SQLITE_CHECKPOINT_FULL,
    Restart = raw.SQLITE_CHECKPOINT_RESTART,
    Truncate = raw.SQLITE_CHECKPOINT_TRUNCATE,
}

public enum SqliteSynchronous {
    Off,
    Normal,
    Full,
    Extra,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SqliteAddress(Option<FilePath> Path = default, Option<StoreSchema> Schema = default, Option<NodaTime.Duration> BusyTimeout = default,
    Option<JsonSerializerOptions> JsonOptions = default) : StoreAddress {
    public Option<SqliteSynchronous> Synchronous { get; init; }

    public Option<int> WalAutoCheckpointPages { get; init; }

    public bool PoolReaders { get; init; } = true;

    public int MaxReaders { get; init; } = Environment.ProcessorCount;

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => from configuration in IO.lift((
               Fault.Unless(BusyTimeout.ForAll(static span => span >= NodaTime.Duration.Zero), StorageReason.Invalid, BusyTimeout),
               Fault.Unless(Synchronous.ForAll(Enum.IsDefined), StorageReason.Invalid, Synchronous),
               Fault.Unless(WalAutoCheckpointPages.ForAll(pages => Path.IsSome && pages >= 0), StorageReason.Invalid, WalAutoCheckpointPages),
               Fault.Unless(MaxReaders >= 1, StorageReason.Invalid, (Member: nameof(MaxReaders), Value: MaxReaders)))
               .Apply(static (_, _, _, _) => unit).As())
           from native in IO.lift(static () => SqliteNative.Provider.Value)
           from store in SqliteInterpreter.Open(this, now)
           select store;

    public static Operation<T> Session<T>(Func<DataConnection, IO<T>> work, SqlAccess access = SqlAccess.Read, Option<IsolationLevel> isolation = default)
        => Operation.For<SqliteInterpreter, T>(Replay.Once, (sqlite, scope) => access switch {
            SqlAccess.Read or SqlAccess.Write => sqlite.Session(access, work, isolation || Some(IsolationLevel.Serializable), scope),
            SqlAccess.Direct when isolation.IsNone => sqlite.Session(access, work, scope: scope),
            SqlAccess.Direct => Fault.Of(StorageReason.Invalid, (access, isolation)),
            _ => Fault.Of(StorageReason.Invalid, access),
        });

    public static Operation<Unit> Backup(FilePath destination, TimeProvider clock, int pagesPerStep = 64)
        => Operation.For<SqliteInterpreter, Unit>(Replay.Idempotent, (sqlite, scope) => sqlite.Backup(destination, clock, pagesPerStep, scope));

    public static Operation<(int LogPages, int CheckpointedPages)> Checkpoint(SqliteCheckpoint mode)
        => Operation.For<SqliteInterpreter, (int LogPages, int CheckpointedPages)>(Replay.Idempotent, (sqlite, scope) => sqlite.Checkpoint(mode, scope));

    public static Operation<Unit> Optimize()
        => Operation.For<SqliteInterpreter, Unit>(Replay.Idempotent, static (sqlite, scope) => sqlite.Optimize(scope));

    /// <summary>Stream an existing fixed-size BLOB cell incrementally inside a read transaction.</summary>
    public static Operation<TResult> ReadBlob<TRow, TResult>(ColumnRef<TRow> column, long rowId, Func<SqliteBlob, CancellationToken, ValueTask<TResult>> consume)
        where TRow : class
        => Operation.For<SqliteInterpreter, TResult>(Replay.Once, (sqlite, scope) => sqlite.Blob(column, rowId, consume, writable: false, None, scope));

    /// <summary>Write a fixed-size BLOB cell incrementally inside a write transaction, optionally pre-allocating with zeroblob.</summary>
    public static Operation<TResult> WriteBlob<TRow, TResult>(ColumnRef<TRow> column, long rowId, Func<SqliteBlob, CancellationToken, ValueTask<TResult>> write,
        Option<long> allocateBytes = default) where TRow : class
        => Operation.For<SqliteInterpreter, TResult>(Replay.Once, (sqlite, scope) => sqlite.Blob(column, rowId, write, writable: true, allocateBytes, scope));
}
