using System.Runtime.InteropServices;
using SQLitePCL;

namespace Rasm.Data.Sqlite;

// --- [SERVICES] ------------------------------------------------------------------------

internal static class SqliteNative {
    private static readonly Seq<(Func<bool> Hosts, string Family, (string Sqlite, string Vector) Files)> s_systems = [
        (OperatingSystem.IsMacOS, "osx", ("libe_sqlite3.dylib", "vec0.dylib")),
        (OperatingSystem.IsWindows, "win", ("rasm_sqlite3.dll", "vec0.dll")),
        (OperatingSystem.IsLinux, "linux", ("libe_sqlite3.so", "vec0.so")),
    ];
    private static readonly string s_folder = typeof(SqliteNative).Assembly.Location switch {
        { Length: > 0 } location => Path.GetDirectoryName(location.AsSpan()).ToString(),
        _ => AppContext.BaseDirectory,
    };

    internal static Lazy<Fin<Unit>> Provider { get; } = new(static () => Located(static files => files.Sqlite).Bind(Loaded));

    internal static Lazy<Option<string>> Vector { get; } = new(static () => Located(static files => files.Vector).ToOption());

    private static Fin<string> Located(Func<(string Sqlite, string Vector), string> file)
        => from system in s_systems.Find(static row => row.Hosts()).ToFin(Fault.Of(DataReason.Unavailable, RuntimeInformation.OSDescription))
           let name = file(system.Files)
           let rid = $"{system.Family}-{RuntimeInformation.ProcessArchitecture.ToString().ToLowerInvariant()}"
           let candidates = Seq(Path.Join(s_folder, "runtimes", rid, "native", name), Path.Join(s_folder, name))
           from path in candidates.Find(File.Exists).ToFin(Fault.Of(DataReason.Unavailable, candidates))
           select path;

    private static Fin<Unit> Loaded(string path)
        => from bound in (from handle in Try.lift(() => SQLitePCL.NativeLibrary.Load(path))
                          from setup in Try.lift(() => SQLite3Provider_dynamic_cdecl.Setup("e_sqlite3", SQLitePCL.NativeLibrary.Setup(handle)))
                          from provided in Try.lift(() => raw.SetProvider(new SQLite3Provider_dynamic_cdecl()))
                          from frozen in Try.lift(() => raw.FreezeProvider())
                          select frozen)
               .Run()
               .MapFail(error => Fault.Of(DataReason.Unavailable, path, inner: error))
           let build = (Path: path, Version: raw.sqlite3_libversion_number(), Fts5: raw.sqlite3_compileoption_used("ENABLE_FTS5"), ThreadSafe: raw.sqlite3_threadsafe())
           from built in Fault.Unless(build is { Version: >= 3_053_000, Fts5: not 0, ThreadSafe: not 0 }, DataReason.Unavailable, build)
           select built;
}
