using System.Runtime.CompilerServices;
using System.Runtime.Loader;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;
using Xunit;

namespace Tests;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class RhinoProcess {

    // --- [PROFILE]

    private static partial DirectoryInfo? CreateProfile() => null;

    private static partial void Prepare(string application, DirectoryInfo? profile) {
        Resolver.Initialize(Path.GetFullPath(Path.Join(application, "..")));
        string[] runtimes = Directory.GetDirectories(
            Path.GetFullPath(Path.Join(Resolver.RhinoSystemDirectory, "..", "Plug-ins")),
            "net*.*",
            new EnumerationOptions { RecurseSubdirectories = true });
        AssemblyLoadContext.Default.Resolving += (context, name) =>
            runtimes.Select(folder => Path.Combine(folder, $"{name.Name}.dll")).Where(File.Exists).Select(context.LoadFromAssemblyPath).FirstOrDefault();
    }

    internal static partial string[] TakeRefusals() => [];

    // --- [RUN_LOOP]

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static partial void Pump(RhinoCore core, Task tests) {
        while (!tests.Wait(TimeSpan.FromMilliseconds(10))) {
            core.DoEvents();
            Eto.Forms.Application.Instance?.RunIteration();
        }
    }

    // --- [DOCUMENTS]

    private static partial RhinoDoc Untitled() => RhinoDoc.Create(modelTemplateFileName: null);

    private static partial void Close(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        using RhinoDoc replacement = RhinoDoc.Create(modelTemplateFileName: null);
        Assert.DoesNotContain(RhinoDoc.OpenDocuments(), open => open.RuntimeSerialNumber == serial);
    }
}
