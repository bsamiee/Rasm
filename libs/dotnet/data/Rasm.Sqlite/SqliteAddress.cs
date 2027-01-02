using System.Data;
using System.Text.Json.Serialization.Metadata;
using LinqToDB.Data;
using Microsoft.Data.Sqlite;
using NodaTime;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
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

public enum SqliteJournal {
    Delete,
    Truncate,
    Persist,
    Wal,
}

public enum SqliteVacuum {
    None,
    Full,
    Incremental,
}

public sealed record SqliteAddress(Option<FilePath> Path = default, Option<StoreSchema> Schema = default, Option<NodaTime.Duration> BusyTimeout = default) : StoreAddress {
    internal sealed record EventCodec(string Name, Func<object, Fin<EncodedBytes>> Encode, Func<ReadOnlyMemory<byte>, Fin<object>> Decode);

    internal HashMap<Type, EventCodec> EventTypes { get; private init; }

    public bool ReadOnly { get; init; }
    public SqliteJournal Journal { get; init; } = SqliteJournal.Wal;
    public SqliteVacuum Vacuum { get; init; } = SqliteVacuum.Incremental;
    public Option<Action<SqliteConnection>> ConfigureConnection { get; init; }
    public Option<SqliteSynchronous> Synchronous { get; init; }
    public Option<int> WalAutoCheckpointPages { get; init; }
    public bool PoolReaders { get; init; } = true;
    public int MaxReaders { get; init; } = Environment.ProcessorCount;
    public int ProgressInterval { get; init; } = 1_000;

    public SqliteAddress WithEvent<TEvent>(string name, Option<StoreCodec<TEvent>> codec = default) where TEvent : class {
        ArgumentException.ThrowIfNullOrWhiteSpace(name);
        StoreCodec<TEvent> format = codec.IfNone(static () => StoreCodec.Json<TEvent>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver())));
        return this with {
            EventTypes = EventTypes.AddOrUpdate(typeof(TEvent), new EventCodec(name,
                value => format.Encode((TEvent)value),
                bytes => format.Decode(new EncodedBytes(format.Kind, bytes)).Map<object>(static value => value))),
        };
    }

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

    public static Operation<TResult> ReadBlob<TRow, TResult>(ColumnRef<TRow> column, long rowId, Func<SqliteBlob, CancellationToken, ValueTask<TResult>> consume)
        where TRow : class
        => Operation.For<SqliteInterpreter, TResult>(Replay.Once, (sqlite, scope) => sqlite.Blob(column, rowId, consume, writable: false, None, scope));

    public static Operation<TResult> WriteBlob<TRow, TResult>(ColumnRef<TRow> column, long rowId, Func<SqliteBlob, CancellationToken, ValueTask<TResult>> write,
        Option<long> allocateBytes = default) where TRow : class
        => Operation.For<SqliteInterpreter, TResult>(Replay.Once, (sqlite, scope) => sqlite.Blob(column, rowId, write, writable: true, allocateBytes, scope));

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => from configuration in IO.lift((
               Fault.Unless(BusyTimeout.ForAll(static span => span >= NodaTime.Duration.Zero), StorageReason.Invalid, BusyTimeout),
               Fault.Unless(Synchronous.ForAll(Enum.IsDefined), StorageReason.Invalid, Synchronous),
               Fault.Unless(WalAutoCheckpointPages.ForAll(pages => Path.IsSome && !ReadOnly && Journal is SqliteJournal.Wal && pages >= 0), StorageReason.Invalid, WalAutoCheckpointPages),
               Fault.Unless(Enum.IsDefined(Journal) && Enum.IsDefined(Vacuum) && (!ReadOnly || Path.IsSome), StorageReason.Invalid, (Journal, Vacuum, ReadOnly)),
               Fault.Unless(MaxReaders >= 1, StorageReason.Invalid, (Member: nameof(MaxReaders), Value: MaxReaders)),
               Fault.Unless(EventTypes.Values.Map(static codec => codec.Name).ToHashSet(StringComparer.Ordinal).Count == EventTypes.Count, StorageReason.Taken, nameof(EventTypes)))
               .Apply(static (_, _, _, _, _, _) => unit).As())
           from native in IO.lift(static () => SqliteNative.Provider.Value)
           from store in SqliteInterpreter.Open(this, now)
           select store;
}
