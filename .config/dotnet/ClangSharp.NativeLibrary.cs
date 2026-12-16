using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using Microsoft.CodeAnalysis;

namespace Rasm.ClangSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Embedded]
internal static class BundledNativeLibrary {
    public static void Register(Assembly assembly, string library) {
        AssemblyLoadContext context = AssemblyLoadContext.GetLoadContext(assembly)
            ?? throw new InvalidOperationException($"{assembly.FullName} has no load context");
        Lazy<nint> bundled = new(() => (OperatingSystem.IsMacOS(), assembly.Location) switch {
            (true, { Length: > 0 } location) => NativeLibrary.Load(Path.Join(Path.GetDirectoryName(location.AsSpan()), $"lib{library}.dylib") switch {
                var local when File.Exists(local) || AppContext.GetData("APP_CONTEXT_DEPS_FILES") is null => local,
                var local => ComponentPath(location, library) ?? EntryPath(assembly, library) ?? local,
            }),
            (false, { Length: > 0 } location) when ComponentPath(location, library) is { } file => NativeLibrary.Load(file),
            _ => 0,
        });
        Func<Assembly, string, nint> resolve = (requester, name) =>
            ReferenceEquals(requester, assembly) && string.Equals(name, library, StringComparison.Ordinal) ? bundled.Value : 0;
        context.ResolvingUnmanagedDll += resolve;
        context.Unloading += loaded => loaded.ResolvingUnmanagedDll -= resolve;
    }

    private static string? ComponentPath(string location, string library) => new AssemblyDependencyResolver(location).ResolveUnmanagedDllToPath(library);

    private static string? EntryPath(Assembly assembly, string library)
        => Assembly.GetEntryAssembly() is { Location: { Length: > 0 } location } entry &&
        ReferenceEquals(AssemblyLoadContext.GetLoadContext(assembly), AssemblyLoadContext.GetLoadContext(entry))
            ? ComponentPath(location, library)
            : null;
}
