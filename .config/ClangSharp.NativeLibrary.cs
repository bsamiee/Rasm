using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace Rasm.ClangSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class BundledNativeLibrary {
    public static void Register(Assembly assembly, string library) {
        if (assembly.Location is not { Length: > 0 } location)
            return;

        Lazy<nint> bundled = new(() => Load(assembly, location, library));
        NativeLibrary.SetDllImportResolver(assembly, (name, _, _) => string.Equals(name, library, StringComparison.Ordinal) ? bundled.Value : 0);
    }

    private static nint Load(Assembly assembly, string location, string library) =>
        OperatingSystem.IsMacOS() ? NativeLibrary.Load(MacOSPath(assembly, location, library)) :
        ComponentPath(location, library) is { } file ? NativeLibrary.Load(file) : 0;

    private static string MacOSPath(Assembly assembly, string location, string library) {
        string local = Path.Join(Path.GetDirectoryName(location.AsSpan()), $"lib{library}.dylib");
        if (File.Exists(local))
            return local;
        if (AppContext.GetData("APP_CONTEXT_DEPS_FILES") is not null) {
            string? resolved = ComponentPath(location, library) ?? EntryPath(assembly, library);
            if (resolved is not null)
                return resolved;
        }

        throw new DllNotFoundException(local);
    }

    private static string? ComponentPath(string location, string library) =>
        new AssemblyDependencyResolver(location).ResolveUnmanagedDllToPath(library);

    private static string? EntryPath(Assembly assembly, string library) =>
        Assembly.GetEntryAssembly() is { Location: { Length: > 0 } location } entry &&
        ReferenceEquals(AssemblyLoadContext.GetLoadContext(assembly), AssemblyLoadContext.GetLoadContext(entry))
            ? ComponentPath(location, library)
            : null;
}
