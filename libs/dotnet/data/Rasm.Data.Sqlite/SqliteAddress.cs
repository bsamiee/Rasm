using System.Data;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.Json;
using LinqToDB.Data;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using SQLitePCL;

namespace Rasm.Data.Sqlite;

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

    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => from configuration in IO.lift((
               Fault.Unless(BusyTimeout.ForAll(static span => span >= NodaTime.Duration.Zero), DataReason.Invalid, BusyTimeout),
               Fault.Unless(Synchronous.ForAll(Enum.IsDefined), DataReason.Invalid, Synchronous),
               Fault.Unless(WalAutoCheckpointPages.ForAll(pages => Path.IsSome && pages >= 0), DataReason.Invalid, WalAutoCheckpointPages))
               .Apply(static (_, _, _) => unit).As())
           from native in IO.lift(static () => SqliteNative.Provider.Value)
           from store in SqliteInterpreter.Open(this, now, SqliteNative.Vector.Value)
           select store;

    /// <summary>Run a LINQ to DB query in a read transaction. Consume rows within the callback.</summary>
    public static Operation<T> Read<T>(Func<DataConnection, IO<T>> query, IsolationLevel isolation = IsolationLevel.Serializable)
        => Operation.For<SqliteInterpreter, T>(Replay.Once, (sqlite, scope) => sqlite.Session(SqlAccess.Read, (db, _) => query(db), Some(isolation), scope));

    /// <summary>Commit a LINQ to DB unit of work when the callback succeeds.</summary>
    public static Operation<T> Write<T>(Func<DataConnection, IO<T>> work, IsolationLevel isolation = IsolationLevel.Serializable)
        => Operation.For<SqliteInterpreter, T>(Replay.Once, (sqlite, scope) => sqlite.Session(SqlAccess.Write, (db, _) => work(db), Some(isolation), scope));

    public static Operation<Unit> Backup(FilePath destination) => Operation.For<SqliteInterpreter, Unit>(Replay.Idempotent, (sqlite, scope) => sqlite.Backup(destination, scope));

    public static Operation<(int LogPages, int CheckpointedPages)> Checkpoint(SqliteCheckpoint mode)
        => Operation.For<SqliteInterpreter, (int LogPages, int CheckpointedPages)>(Replay.Idempotent, (sqlite, scope) => sqlite.Checkpoint(mode, scope));
}

// --- [SERVICES] ------------------------------------------------------------------------

file static class SqliteNative {
    private const string ProviderName = "e_sqlite3";

    private static Fin<string> SqliteWindowsLibrary
        => toSeq(typeof(SqliteNative).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>())
            .Find(static attribute => attribute.Key is nameof(SqliteWindowsLibrary))
            .Bind(static attribute => Optional(attribute.Value))
            .Filter(static name => name is { Length: > 0 })
            .ToFin(Fault.Of(DataReason.Unavailable, nameof(SqliteWindowsLibrary)));

    internal static Lazy<Fin<Unit>> Provider { get; } = new(static () =>
        from library in OperatingSystem.IsWindows() ? SqliteWindowsLibrary : ProviderName
        from bound in (from handle in Try.lift(() => System.Runtime.InteropServices.NativeLibrary.Load(library, typeof(SqliteNative).Assembly, searchPath: null))
                       from setup in Try.lift(() => SQLite3Provider_dynamic_cdecl.Setup(ProviderName, new Exports(handle)))
                       from provided in Try.lift(static () => raw.SetProvider(new SQLite3Provider_dynamic_cdecl()))
                       select provided)
            .Run()
            .MapFail(error => Fault.Of(DataReason.Unavailable, library, inner: error))
        let build = (Library: library, Version: raw.sqlite3_libversion_number(), Fts5: raw.sqlite3_compileoption_used("ENABLE_FTS5"), ThreadSafe: raw.sqlite3_threadsafe())
        from built in Fault.Unless(build is { Version: >= 3_053_000, Fts5: not 0, ThreadSafe: not 0 }, DataReason.Unavailable, build)
        from frozen in Try.lift(static () => raw.FreezeProvider()).Run().MapFail(error => Fault.Of(DataReason.Unavailable, library, inner: error))
        select frozen);

    internal static Lazy<Option<string>> Vector { get; } = new(static () =>
        from name in Seq<(bool Supported, string File)>((OperatingSystem.IsMacOS(), "vec0.dylib"), (OperatingSystem.IsWindows(), "vec0.dll"), (OperatingSystem.IsLinux(), "vec0.so"))
            .Find(static row => row.Supported).Map(static row => row.File)
        let relatives = Seq(Path.Join("runtimes", RuntimeInformation.RuntimeIdentifier, "native", name), name)
        from path in (relatives.Choose(static relative => FilePath.Of(typeof(SqliteNative).Assembly, relative).ToOption())
                + relatives.Choose(static relative => FilePath.From(Path.Join(AppContext.BaseDirectory, relative)).ToOption()))
            .Find(static candidate => File.Exists(candidate))
        select path.To());

    private sealed class Exports(nint handle) : IGetFunctionPointer {
        public nint GetFunctionPointer(string name) => System.Runtime.InteropServices.NativeLibrary.TryGetExport(handle, name, out nint address) ? address : 0;
    }
}
