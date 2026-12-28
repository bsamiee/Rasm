using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace Rasm.ClangSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class BundledNativeLibrary {
    private static Lazy<nint> s_bundled = new((nint)0);

    public static nint Export(string function) => NativeLibrary.GetExport(s_bundled.Value, function);

    public static void Register(Assembly assembly, string library, bool shared = false) {
        s_bundled = new(() => Located(assembly, library, shared));
        NativeLibrary.SetDllImportResolver(assembly, (name, _, _) => string.Equals(name, library, StringComparison.Ordinal) ? s_bundled.Value : 0);
    }

    public static nint Located(Assembly assembly, string library, bool shared = false)
        => assembly.Location switch {
            "" => 0,
            var location when Path.GetDirectoryName(location) is var folder
                && (OperatingSystem.IsMacOS() ? $"lib{library}.dylib" : OperatingSystem.IsWindows() ? $"{library}.dll" : $"lib{library}.so") is var file
                && System.Array.Find([Path.Join(folder, file), Path.Join(folder, "runtimes", RuntimeInformation.RuntimeIdentifier, "native", file)], File.Exists) is { } found
                => shared && OperatingSystem.IsMacOS() && NativeLibrary.TryLoad($"@rpath/{file}", out nint image) ? image : NativeLibrary.Load(found),
            var location when AppContext.GetData("APP_CONTEXT_DEPS_FILES") is not null
                && new AssemblyDependencyResolver(location).ResolveUnmanagedDllToPath(library) is { } component => NativeLibrary.Load(component),
            _ => 0,
        };
}
