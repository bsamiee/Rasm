using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace Rasm.ClangSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class BundledNativeLibrary {
    public static void Register(Assembly assembly, string library, bool shared = false) {
        Lazy<nint> bundled = new(() => assembly.Location switch {
            "" => 0,
            var location when OperatingSystem.IsMacOS()
                && $"lib{library}.dylib" is var file
                && Path.Join(Path.GetDirectoryName(location.AsSpan()), file) is var beside
                && File.Exists(beside) => shared && NativeLibrary.TryLoad($"@rpath/{file}", out nint image) ? image : NativeLibrary.Load(beside),
            var location when AppContext.GetData("APP_CONTEXT_DEPS_FILES") is not null
                && new AssemblyDependencyResolver(location).ResolveUnmanagedDllToPath(library) is { } component => NativeLibrary.Load(component),
            _ => 0,
        });
        NativeLibrary.SetDllImportResolver(assembly, (name, _, _) => string.Equals(name, library, StringComparison.Ordinal) ? bundled.Value : 0);
    }
}
