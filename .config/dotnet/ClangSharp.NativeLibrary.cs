using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace Rasm.ClangSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class BundledNativeLibrary {
    private static readonly ConditionalWeakTable<Assembly, Lazy<nint>> s_bundled = [];

    public static nint Export(string function)
        => s_bundled.TryGetValue(typeof(BundledNativeLibrary).Assembly, out Lazy<nint>? image)
            ? NativeLibrary.GetExport(image.Value, function)
            : throw new DllNotFoundException(function);

    public static void Register(Assembly assembly, string library, bool shared = false) {
        Lazy<nint> image = new(() => Located(assembly, library, shared));
        s_bundled.Add(assembly, image);
        NativeLibrary.SetDllImportResolver(assembly, (name, _, _) => string.Equals(name, library, StringComparison.Ordinal) ? image.Value : 0);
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
