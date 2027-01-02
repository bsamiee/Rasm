using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace Rasm.ClangSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class BundledNativeLibrary {
    private static readonly Assembly s_assembly = typeof(BundledNativeLibrary).Assembly;
    private static readonly ConcurrentDictionary<string, Func<nint>> s_images = new(StringComparer.Ordinal);

    static BundledNativeLibrary()
        => NativeLibrary.SetDllImportResolver(s_assembly, static (name, _, _) => s_images.GetValueOrDefault(name)?.Invoke() ?? 0);

    internal static nint Export(string library, string function) => NativeLibrary.GetExport(s_images[library](), function);

    internal static void Register(string library, bool shared = false)
        => s_images.GetOrAdd(library, static (name, process) => {
            nint image = 0;
            bool loaded = false;
            object? gate = process ? AssemblyLoadContext.Default : null;
            string file = OperatingSystem.IsMacOS() ? $"lib{name}.dylib" : OperatingSystem.IsWindows() ? $"{name}.dll" : $"lib{name}.so";
            Func<nint> open = () => s_assembly.Location switch {
                _ when process && NativeLibrary.TryLoad($"@rpath/{file}", out nint existing) => existing,
                var location when Path.GetDirectoryName(location) is { Length: > 0 } folder
                    && (System.Array.Find([Path.Join(folder, file), Path.Join(folder, "runtimes", RuntimeInformation.RuntimeIdentifier, "native", file)], File.Exists)
                        ?? (AppContext.GetData("APP_CONTEXT_DEPS_FILES") is null ? null : new AssemblyDependencyResolver(location).ResolveUnmanagedDllToPath(name))) is { } path
                    => NativeLibrary.Load(path),
                _ => NativeLibrary.Load(name, s_assembly, searchPath: null),
            };
            return () => LazyInitializer.EnsureInitialized(ref image, ref loaded, ref gate, open);
        }, shared && OperatingSystem.IsMacOS());
}
