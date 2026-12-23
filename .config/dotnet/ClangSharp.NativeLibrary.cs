using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using Microsoft.CodeAnalysis;

namespace Microsoft.CodeAnalysis {
    [Embedded]
    internal sealed partial class EmbeddedAttribute : Attribute;
}

namespace Rasm.ClangSharp {

    // --- [OPERATIONS] ------------------------------------------------------------------

    [Embedded]
    internal static class BundledNativeLibrary {
        public static void Register(Assembly assembly, string library) {
            Lazy<nint> bundled = new(() => assembly.Location switch {
                "" => 0,
                var location when OperatingSystem.IsMacOS()
                    && Path.Join(Path.GetDirectoryName(location.AsSpan()), $"lib{library}.dylib") is var beside
                    && File.Exists(beside) => NativeLibrary.Load(beside),
                var location when AppContext.GetData("APP_CONTEXT_DEPS_FILES") is not null
                    && new AssemblyDependencyResolver(location).ResolveUnmanagedDllToPath(library) is { } component => NativeLibrary.Load(component),
                _ => 0,
            });
            NativeLibrary.SetDllImportResolver(assembly, (name, _, _) => string.Equals(name, library, StringComparison.Ordinal) ? bundled.Value : 0);
        }
    }
}
