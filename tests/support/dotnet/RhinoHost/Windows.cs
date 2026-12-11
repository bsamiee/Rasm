using System.Runtime.CompilerServices;
using System.Runtime.Loader;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

namespace Rasm.Rhino.Host;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static partial class RhinoPlatform {

    internal static partial IDisposable? Prepare(string application, string scratchPrefix, string hostKind) {
        if (!File.Exists(application))
            throw new FileNotFoundException("Rhino core DLL is missing.", application);
        Resolver.Initialize(new FileInfo(application).DirectoryName ?? throw new InvalidOperationException($"Rhino core DLL has no parent folder: {application}."));
        string plugIns = Path.GetFullPath(Path.Join(Resolver.RhinoSystemDirectory, "..", "Plug-ins"));
        ImmutableArray<string> runtimes = [.. Directory.EnumerateDirectories(plugIns, "net*.*", new EnumerationOptions { RecurseSubdirectories = true, MatchType = MatchType.Simple })];
        AssemblyLoadContext.Default.Resolving += (context, name) =>
            runtimes
                .Select(folder => Path.Combine(folder, $"{name.Name}.dll"))
                .Where(File.Exists)
                .Select(context.LoadFromAssemblyPath)
                .FirstOrDefault();
        return null;
    }

    internal static partial IDisposable? Reserve(string hostKind) => null;

    internal static partial void RequestWindowedLicense() { }

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static partial void Pump(RhinoCore core, Task work, string hostKind) {
        WaitHandle completed = ((IAsyncResult)work).AsyncWaitHandle;
        while (!completed.WaitOne(TimeSpan.FromMilliseconds(10))) {
            core.DoEvents();
            Eto.Forms.Application.Instance?.RunIteration();
        }
    }

    internal static partial void EndHostedProcess(int status) { }

    internal static partial RhinoDoc? Untitled() => RhinoDoc.Create(modelTemplateFileName: null);

    internal static partial void Close(RhinoDoc doc, string hostKind) {
        if (doc.IsHeadless) {
            doc.Dispose();
            return;
        }

        uint serial = doc.RuntimeSerialNumber;
        doc.Modified = false;
        using RhinoDoc replacement = RhinoDoc.Create(modelTemplateFileName: null);
        if (RhinoDoc.OpenDocuments().Any(open => open.RuntimeSerialNumber == serial))
            throw new InvalidOperationException($"Rhino did not close the replaced viewed {hostKind} document.");
    }
}
