using System.Runtime.InteropServices;
using System.Text.Json;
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

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SqliteAddress(Option<FilePath> Path = default, Option<StoreSchema> Schema = default, Option<NodaTime.Duration> BusyTimeout = default,
    Option<JsonSerializerOptions> JsonOptions = default) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => from timeout in IO.lift(Fault.Unless(BusyTimeout.ForAll(static span => span >= NodaTime.Duration.Zero), DataReason.Invalid, (typeof(SqliteAddress), BusyTimeout)))
           from native in IO.lift(static () => SqliteNative.Provider.Value)
           from store in SqliteInterpreter.Open(this, now, SqliteNative.Vector.Value)
           select store;

    public static Operation<Unit> Backup(FilePath destination)
        => Operation.For<SqliteInterpreter, Unit>(Replay.Idempotent, (sqlite, scope) => sqlite.Backup(destination, scope));

    public static Operation<(int LogPages, int CheckpointedPages)> Checkpoint(SqliteCheckpoint mode)
        => Operation.For<SqliteInterpreter, (int LogPages, int CheckpointedPages)>(Replay.Idempotent, (sqlite, scope) => sqlite.Checkpoint(mode, scope));
}

// --- [SERVICES] ------------------------------------------------------------------------

file static class SqliteNative {
    private static readonly Seq<(Func<bool> Hosts, string Sqlite, string Vector)> s_systems = [
        (OperatingSystem.IsMacOS, "libe_sqlite3.dylib", "vec0.dylib"),
        (OperatingSystem.IsWindows, "sqlite3_3550.dll", "vec0.dll"),
        (OperatingSystem.IsLinux, "libe_sqlite3.so", "vec0.so"),
    ];

    internal static Lazy<Fin<Unit>> Provider { get; } = new(static () =>
        from path in Located(static files => files.Sqlite)
        from bound in (from handle in Try.lift(() => System.Runtime.InteropServices.NativeLibrary.Load(path.To()))
                       from setup in Try.lift(() => SQLite3Provider_dynamic_cdecl.Setup("e_sqlite3", new Exports(handle)))
                       from provided in Try.lift(() => raw.SetProvider(new SQLite3Provider_dynamic_cdecl()))
                       select provided)
            .Run()
            .MapFail(error => Fault.Of(DataReason.Unavailable, path, inner: error))
        let build = (Path: path, Version: raw.sqlite3_libversion_number(), Fts5: raw.sqlite3_compileoption_used("ENABLE_FTS5"), ThreadSafe: raw.sqlite3_threadsafe())
        from built in Fault.Unless(build is { Version: >= 3_053_000, Fts5: not 0, ThreadSafe: not 0 }, DataReason.Unavailable, build)
        from frozen in Try.lift(static () => raw.FreezeProvider()).Run().MapFail(error => Fault.Of(DataReason.Unavailable, path, inner: error))
        select frozen);

    internal static Lazy<Option<string>> Vector { get; } = new(static () => Located(static files => files.Vector).Map(static path => path.To()).ToOption());

    private static Fin<FilePath> Located(Func<(Func<bool> Hosts, string Sqlite, string Vector), string> file)
        => from name in s_systems.Find(static system => system.Hosts()).Map(file)
               .ToFin(Fault.Of(DataReason.Unavailable, (RuntimeInformation.OSDescription, RuntimeInformation.ProcessArchitecture)))
           let relatives = Seq(Path.Join("runtimes", RuntimeInformation.RuntimeIdentifier, "native", name), name)
           let candidates = (relatives.Choose(static relative => FilePath.Of(typeof(SqliteNative).Assembly, relative).ToOption())
                   + relatives.Choose(static relative => FilePath.From(Path.Join(AppContext.BaseDirectory, relative)).ToOption()))
               .Distinct()
               .Strict()
           from path in candidates.Find(static candidate => File.Exists(candidate)).ToFin(Fault.Of(DataReason.Unavailable, candidates))
           select path;

    private sealed class Exports(nint handle) : IGetFunctionPointer {
        public nint GetFunctionPointer(string name) => System.Runtime.InteropServices.NativeLibrary.TryGetExport(handle, name, out nint address) ? address : 0;
    }
}
