using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.Loader;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoPlatform {
    internal static partial Option<string> AlertLog => None;

    internal static partial Action? Prepare(string application) {
        Resolver.Initialize(application);
        AssemblyLoadContext.Default.Resolving += Resolve;
        return () => AssemblyLoadContext.Default.Resolving -= Resolve;

        Assembly? Resolve(AssemblyLoadContext context, AssemblyName name)
            => Directory.EnumerateFiles(Path.Join(application, "Plug-ins"), $"{name.Name}.dll", SearchOption.AllDirectories).FirstOrDefault() is { } found
                ? context.LoadFromAssemblyPath(found)
                : null;
    }

    internal static partial HostProfile Profile(DirectoryInfo home, string hostKind) {
        (Seq<IO<Unit>> redirect, Seq<IO<Unit>> reset) = Redirected([
            ("HOME", home.FullName), ("XDG_CONFIG_HOME", home.CreateSubdirectory(".config").FullName), ("TMPDIR", home.CreateSubdirectory("tmp").FullName)]);
        return new([], Calls.Each(redirect).Map(unit), Calls.Each(reset).Map(unit));
    }

    internal static partial void RequestWindowedLicense() { }

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static partial void Pump(RhinoCore core, Task work, string hostKind)
        => _ = ((IAsyncResult)work).AsyncWaitHandle.WaitOne();

    internal static partial RhinoDoc? Untitled() => RhinoDoc.Create(modelTemplateFileName: null);

    internal static partial void Close(uint serial, string hostKind)
        => _ = Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Iter(static doc => doc.Dispose());
}
