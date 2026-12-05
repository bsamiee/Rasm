using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace Rasm.ClangSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class BundledNativeLibrary {
    public static void Register(Assembly assembly, string library) {
        if (assembly.Location is not { Length: > 0 } location)
            return;

        Lazy<nint> bundled = new(() =>
            new AssemblyDependencyResolver(location).ResolveUnmanagedDllToPath(library) is { } file ? NativeLibrary.Load(file) : 0);
        NativeLibrary.SetDllImportResolver(assembly, (name, _, _) => string.Equals(name, library, StringComparison.Ordinal) ? bundled.Value : 0);
    }
}
