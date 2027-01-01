using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.Loader;
using System.Windows.Interop;
using System.Windows.Threading;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;
using Xunit;

namespace Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class RhinoProcess {

    // --- [LIFECYCLE]

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void Pump(RhinoCore core, Task tests) {
        DispatcherFrame frame = new();
        bool pumping = true;
        tests.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => frame.Continue = false);
        ComponentDispatcher.ThreadIdle += Idle;
        try {
            Dispatcher.PushFrame(frame);
        } finally {
            pumping = false;
            ComponentDispatcher.ThreadIdle -= Idle;
        }

        async void Idle(object? sender, EventArgs args) {
            ComponentDispatcher.ThreadIdle -= Idle;
            try {
                while (pumping && !tests.IsCompleted && frame.Continue && core.DoIdle())
                    await Dispatcher.Yield(DispatcherPriority.ApplicationIdle);
            } catch (Exception exception) {
                RhinoTestHost.Report(exception);
            } finally {
                if (pumping)
                    ComponentDispatcher.ThreadIdle += Idle;
            }
        }
    }

    // --- [PROFILE]

    private static int Run(string application, string[] args) {
        Resolver.Initialize(Path.GetFullPath(Path.Join(application, "..")));
        string[] runtimes = Directory.GetDirectories(
            Path.GetFullPath(Path.Join(Resolver.RhinoSystemDirectory, "..", "Plug-ins")),
            "net*.*",
            new EnumerationOptions { RecurseSubdirectories = true });
        AssemblyLoadContext.Default.Resolving += Resolve;
        try {
            return RunTests(args);
        } finally {
            AssemblyLoadContext.Default.Resolving -= Resolve;
        }

        Assembly? Resolve(AssemblyLoadContext context, AssemblyName name)
            => runtimes.Select(folder => Path.Combine(folder, $"{name.Name}.dll")).FirstOrDefault(File.Exists) is { } path ? context.LoadFromAssemblyPath(path) : null;
    }

    internal static string[] TakeRefusals() => [];

    // --- [DOCUMENTS]

    private static RhinoDoc Untitled() => RhinoDoc.Create(modelTemplateFileName: null);

    private static void Close(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        using RhinoDoc replacement = Untitled();
        Assert.DoesNotContain(RhinoDoc.OpenDocuments(), open => open.RuntimeSerialNumber == serial);
    }
}
