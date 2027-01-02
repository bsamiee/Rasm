using System.Runtime.CompilerServices;
using System.Runtime.Loader;
using System.Windows.Interop;
using System.Windows.Threading;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;
using Xunit;
using Xunit.v3;

namespace Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoProcess {

    // --- [LIFECYCLE]

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static partial void Pump(RhinoCore core, Task tests) {
        DispatcherFrame frame = new();
        DispatcherTimer wake = new(DispatcherPriority.ApplicationIdle, frame.Dispatcher);
        bool invoking = false;
        wake.Tick += Idle;
        tests.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => frame.Continue = false);
        ComponentDispatcher.ThreadIdle += Idle;
        try {
            wake.Start();
            Dispatcher.PushFrame(frame);
        } finally {
            ComponentDispatcher.ThreadIdle -= Idle;
            wake.Stop();
        }

        Assert.True(tests.IsCompleted, "The Rhino dispatcher exited before the run completed.");

        void Idle(object? sender, EventArgs args) {
            if (invoking || tests.IsCompleted || !frame.Continue || (sender != wake && wake.IsEnabled))
                return;
            invoking = true;
            wake.Stop();
            ExceptionAggregator failures = new();
            wake.IsEnabled = failures.Run(core.DoIdle, defaultValue: false) && !tests.IsCompleted && frame.Continue;
            invoking = false;
            if (failures.ToException() is { } fault)
                RhinoTestHost.Report(fault);
        }
    }

    // --- [PROFILE]

    private static void Prepare(string application) {
        Resolver.Initialize(new FileInfo(application).DirectoryName ?? throw new InvalidOperationException($"Rhino core DLL has no parent folder: {application}."));
        string[] runtimes = Directory.GetDirectories(
            Path.GetFullPath(Path.Join(Resolver.RhinoSystemDirectory, "..", "Plug-ins")),
            "net*.*",
            new EnumerationOptions { RecurseSubdirectories = true });
        AssemblyLoadContext.Default.Resolving += (context, name)
            => runtimes.Select(folder => Path.Combine(folder, $"{name.Name}.dll")).FirstOrDefault(File.Exists) is { } path ? context.LoadFromAssemblyPath(path) : null;
    }

    private static string[] Seed(DirectoryInfo profile) {
        string temporary = profile.CreateSubdirectory("Temp").FullName;
        Environment.SetEnvironmentVariable("HOME", profile.FullName);
        Environment.SetEnvironmentVariable("USERPROFILE", profile.FullName);
        Environment.SetEnvironmentVariable("TEMP", temporary);
        Environment.SetEnvironmentVariable("TMP", temporary);
        Environment.SetEnvironmentVariable("APPDATA", profile.CreateSubdirectory(Path.Join("AppData", "Roaming")).FullName);
        Environment.SetEnvironmentVariable("LOCALAPPDATA", profile.CreateSubdirectory(Path.Join("AppData", "Local")).FullName);
        return ["/notemplate", $"/scheme={profile.Name}"];
    }

    internal static string[] TakeRefusals() => [];

    // --- [DOCUMENTS]

    private static RhinoDoc Untitled() => RhinoDoc.Create(modelTemplateFileName: null);

    private static void Close(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        if (serial != RhinoDoc.ActiveDoc?.RuntimeSerialNumber)
            throw new InvalidOperationException("Rhino can only replace the active viewed document.");
        doc.Modified = false;
        using RhinoDoc replacement = Untitled();
        Assert.Null(RhinoDoc.FromRuntimeSerialNumber(serial));
    }
}
