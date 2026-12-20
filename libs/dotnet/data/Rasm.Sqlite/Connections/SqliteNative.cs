using System.Reflection;
using System.Runtime.InteropServices;
using Rasm.Storage.Files;

namespace Rasm.Sqlite.Connections;

// --- [SERVICES] ------------------------------------------------------------------------

internal static class SqliteNative {
    private const string ProviderName = "e_sqlite3";
    private const string VecInitSymbol = "sqlite3_vec_init";

    internal static Lazy<Fin<Unit>> Provider { get; } = new(static () =>
        (OperatingSystem.IsWindows()
            ? toSeq(typeof(SqliteNative).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>())
                .Find(static attribute => attribute.Key is "SqliteWindowsLibrary")
                .Bind(static attribute => Optional(attribute.Value))
                .Filter(static name => name is { Length: > 0 })
                .ToFin(Fault.Of(StorageReason.Unavailable, "SqliteWindowsLibrary"))
            : ProviderName)
            .Bind(static library => Try.lift(() => {
                nint handle = NativeLibrary.Load(library, typeof(SqliteNative).Assembly, searchPath: null);
                SQLitePCL.SQLite3Provider_dynamic_cdecl.Setup(ProviderName, new Exports(handle));
                SQLitePCL.raw.SetProvider(new SQLitePCL.SQLite3Provider_dynamic_cdecl());
                return (Library: library, Version: SQLitePCL.raw.sqlite3_libversion_number(), Fts5: SQLitePCL.raw.sqlite3_compileoption_used("ENABLE_FTS5"),
                    ThreadSafe: SQLitePCL.raw.sqlite3_threadsafe());
            }).Run().MapFail(error => Fault.Of(StorageReason.Unavailable, library, inner: error))
                .Bind(static build => Fault.Unless(build is { Version: >= 3_053_000, Fts5: not 0, ThreadSafe: not 0 }, StorageReason.Unavailable, build))
                .Bind(_ => Try.lift(static () => SQLitePCL.raw.FreezeProvider()).Run().MapFail(error => Fault.Of(StorageReason.Unavailable, library, inner: error)))));

    internal static Lazy<Option<string>> Vector { get; } = new(static () => {
        Option<(string Os, string File)> platform = Seq<(bool Supported, string Os, string File)>(
                (OperatingSystem.IsMacOS(), "osx", "vec0.dylib"),
                (OperatingSystem.IsWindows(), "win", "vec0.dll"),
                (OperatingSystem.IsLinux(), "linux", "vec0.so"))
            .Find(static row => row.Supported)
            .Map(static row => (row.Os, row.File));
        string runtime = RuntimeInformation.RuntimeIdentifier;
        int separator = runtime.LastIndexOf('-');
        return from target in platform
               let rids = separator >= 0 ? Seq(runtime, target.Os + runtime[separator..]).Distinct() : Seq(runtime)
               let relatives = rids.Map(rid => Path.Join("runtimes", rid, "native", target.File)).Add(target.File)
               from path in (relatives.Choose(static relative => FilePath.Of(typeof(SqliteNative).Assembly, relative).ToOption())
                       + relatives.Choose(static relative => FilePath.From(Path.Join(AppContext.BaseDirectory, relative)).ToOption()))
                   .Distinct()
                   .Find(static candidate => NativeLibrary.TryLoad(candidate, out nint handle) && ExportsVector(handle))
               select path.To();

        static bool ExportsVector(nint handle) {
            try {
                return NativeLibrary.TryGetExport(handle, VecInitSymbol, out _);
            } finally {
                NativeLibrary.Free(handle);
            }
        }
    });

    private sealed class Exports(nint handle) : SQLitePCL.IGetFunctionPointer {
        public nint GetFunctionPointer(string name) => NativeLibrary.TryGetExport(handle, name, out nint address) ? address : 0;
    }
}
