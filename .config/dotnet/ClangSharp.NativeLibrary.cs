using System.Collections.Concurrent;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace Rasm.ClangSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class BundledNativeLibrary {
    private static readonly ConcurrentDictionary<string, Lazy<nint>> s_images = new(StringComparer.Ordinal);

    static BundledNativeLibrary()
        => NativeLibrary.SetDllImportResolver(typeof(BundledNativeLibrary).Assembly, static (name, _, _) => s_images.TryGetValue(name, out Lazy<nint>? image) ? image.Value : 0);

    public static nint Export(string library, string function) => NativeLibrary.GetExport(s_images[library].Value, function);

    public static void Register(string library, bool shared = false)
        => s_images.TryAdd(library, new(() => Located(typeof(BundledNativeLibrary).Assembly, library, shared)));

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
