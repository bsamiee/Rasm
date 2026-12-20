using System.Data;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.Json;
using LinqToDB.Data;
using Microsoft.Data.Sqlite;
using NodaTime;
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
           from store in SqliteInterpreter.Open(this, now, SqliteNative.Vector.Value)
           select store;

    /// <summary>Run a LINQ to DB query in a read transaction. Consume rows within the callback.</summary>
    public static Operation<T> Read<T>(Func<DataConnection, IO<T>> query, IsolationLevel isolation = IsolationLevel.Serializable)
        => Operation.For<SqliteInterpreter, T>(Replay.Once, (sqlite, scope) => sqlite.Session(SqlAccess.Read, (db, _) => query(db), Some(isolation), scope));

    /// <summary>Commit a LINQ to DB unit of work when the callback succeeds.</summary>
    public static Operation<T> Write<T>(Func<DataConnection, IO<T>> work, IsolationLevel isolation = IsolationLevel.Serializable)
        => Operation.For<SqliteInterpreter, T>(Replay.Once, (sqlite, scope) => sqlite.Session(SqlAccess.Write, (db, _) => work(db), Some(isolation), scope));

    public static Operation<Unit> Backup(FilePath destination, int pagesPerStep = 64)
        => Operation.For<SqliteInterpreter, Unit>(Replay.Idempotent, (sqlite, scope) => sqlite.Backup(destination, pagesPerStep, scope));

    public static Operation<(int LogPages, int CheckpointedPages)> Checkpoint(SqliteCheckpoint mode)
        => Operation.For<SqliteInterpreter, (int LogPages, int CheckpointedPages)>(Replay.Idempotent, (sqlite, scope) => sqlite.Checkpoint(mode, scope));

    public static Operation<Unit> Optimize()
        => Operation.For<SqliteInterpreter, Unit>(Replay.Idempotent, static (sqlite, scope) => sqlite.Optimize(scope));

    /// <summary>Stream an existing fixed-size BLOB cell incrementally inside a read transaction.</summary>
    public static Operation<TResult> ReadBlob<TRow, TResult>(ColumnRef<TRow> column, long rowId, Func<SqliteBlob, CancellationToken, ValueTask<TResult>> consume)
        where TRow : class
        => Operation.For<SqliteInterpreter, TResult>(Replay.Once, (sqlite, scope) => sqlite.ReadBlob(column, rowId, consume, scope));

    /// <summary>Write a fixed-size BLOB cell incrementally inside a write transaction, optionally pre-allocating with zeroblob.</summary>
    public static Operation<TResult> WriteBlob<TRow, TResult>(ColumnRef<TRow> column, long rowId, Func<SqliteBlob, CancellationToken, ValueTask<TResult>> write,
        Option<long> allocateBytes = default) where TRow : class
        => Operation.For<SqliteInterpreter, TResult>(Replay.Once, (sqlite, scope) => sqlite.WriteBlob(column, rowId, write, allocateBytes, scope));
}

// --- [SERVICES] ------------------------------------------------------------------------

file static class SqliteNative {
    private const string ProviderName = "e_sqlite3";
    private const string VecInitSymbol = "sqlite3_vec_init";

    internal static Lazy<Fin<Unit>> Provider { get; } = new(static () =>
        from library in OperatingSystem.IsWindows()
            ? toSeq(typeof(SqliteNative).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>())
                .Find(static attribute => attribute.Key is "SqliteWindowsLibrary")
                .Bind(static attribute => Optional(attribute.Value))
                .Filter(static name => name is { Length: > 0 })
                .ToFin(Fault.Of(StorageReason.Unavailable, "SqliteWindowsLibrary"))
            : ProviderName
        from bound in (from handle in Try.lift(() => System.Runtime.InteropServices.NativeLibrary.Load(library, typeof(SqliteNative).Assembly, searchPath: null))
                       from setup in Try.lift(() => SQLite3Provider_dynamic_cdecl.Setup(ProviderName, new Exports(handle)))
                       from provided in Try.lift(static () => raw.SetProvider(new SQLite3Provider_dynamic_cdecl()))
                       select provided)
            .Run()
            .MapFail(error => Fault.Of(StorageReason.Unavailable, library, inner: error))
        let build = (Library: library, Version: raw.sqlite3_libversion_number(), Fts5: raw.sqlite3_compileoption_used("ENABLE_FTS5"), ThreadSafe: raw.sqlite3_threadsafe())
        from built in Fault.Unless(build is { Version: >= 3_053_000, Fts5: not 0, ThreadSafe: not 0 }, StorageReason.Unavailable, build)
        from frozen in Try.lift(static () => raw.FreezeProvider()).Run().MapFail(error => Fault.Of(StorageReason.Unavailable, library, inner: error))
        select frozen);

    internal static Lazy<Option<string>> Vector { get; } = new(static () => {
        Option<(string Os, string File)> platform = Seq<(bool Supported, string Os, string File)>(
                (OperatingSystem.IsMacOS(), "osx", "vec0.dylib"),
                (OperatingSystem.IsWindows(), "win", "vec0.dll"),
                (OperatingSystem.IsLinux(), "linux", "vec0.so"))
            .Find(static row => row.Supported)
            .Map(static row => (row.Os, row.File));
        Option<string> arch = RuntimeInformation.ProcessArchitecture switch {
            Architecture.Arm64 => Some("arm64"),
            Architecture.X64 => Some("x64"),
            Architecture.X86 => Some("x86"),
            Architecture.Arm => Some("arm"),
            _ => None,
        };
        return from target in platform
               let rids = (arch.Map(value => $"{target.Os}-{value}").ToSeq() + Seq(RuntimeInformation.RuntimeIdentifier)).Distinct()
               let relatives = rids.Map(rid => Path.Join("runtimes", rid, "native", target.File)).Add(target.File)
               from path in (relatives.Choose(static relative => FilePath.Of(typeof(SqliteNative).Assembly, relative).ToOption())
                       + relatives.Choose(static relative => FilePath.From(Path.Join(AppContext.BaseDirectory, relative)).ToOption()))
                   .Distinct()
                   .Find(static candidate => {
                       if (!File.Exists(candidate) || !System.Runtime.InteropServices.NativeLibrary.TryLoad(candidate, out nint handle))
                           return false;
                       try {
                           return System.Runtime.InteropServices.NativeLibrary.TryGetExport(handle, VecInitSymbol, out _);
                       } finally {
                           System.Runtime.InteropServices.NativeLibrary.Free(handle);
                       }
                   })
               select path.To();
    });

    private sealed class Exports(nint handle) : IGetFunctionPointer {
        public nint GetFunctionPointer(string name) => System.Runtime.InteropServices.NativeLibrary.TryGetExport(handle, name, out nint address) ? address : 0;
    }
}
