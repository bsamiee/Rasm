using System.Reflection;
using System.Runtime.InteropServices;
using Microsoft.Data.Sqlite;
using SQLitePCL;

namespace Rasm.Sqlite.Connections;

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
