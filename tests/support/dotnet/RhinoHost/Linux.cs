using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.Loader;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoPlatform {
    internal static partial void Prepare(string application) {
        Resolver.Initialize(application);
        AssemblyLoadContext.Default.Resolving += Resolve;

        Assembly? Resolve(AssemblyLoadContext context, AssemblyName name)
            => Directory.EnumerateFiles(Path.Join(application, "Plug-ins"), $"{name.Name}.dll", SearchOption.AllDirectories).FirstOrDefault() is { } found
                ? context.LoadFromAssemblyPath(found)
                : null;
    }

    internal static partial string[] Enter(DirectoryInfo home) {
        Redirect("HOME", home.FullName);
        Redirect("XDG_CONFIG_HOME", home.CreateSubdirectory(".config").FullName);
        Redirect("TMPDIR", home.CreateSubdirectory("tmp").FullName);
        return [];
    }

    internal static partial void RequestWindowedLicense() { }

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static partial void Pump(RhinoCore core, Task work)
        => _ = ((IAsyncResult)work).AsyncWaitHandle.WaitOne();

    internal static partial RhinoDoc? Untitled() => RhinoDoc.Create(modelTemplateFileName: null);

    internal static partial void Close(uint serial)
        => _ = Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Iter(static doc => doc.Dispose());
}
