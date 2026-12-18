using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.InProcess;
using Xunit;
using Xunit.MicrosoftTestingPlatform;
using Xunit.Sdk;
using Xunit.v3;

[assembly: AssemblyFixture(typeof(Tests.RhinoTestHost))]
[assembly: Parallelization(Mode = ParallelMode.None)]

namespace Tests;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RhinoMode {
    Headless = (int)WindowStyle.NoWindow,
    Interface = (int)WindowStyle.Hidden,
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RhinoTestHost : IAsyncLifetime, INotifyTestLifecycleAsync {

    // --- [CHECKS]

    public async ValueTask InitializeAsync() {
        await RhinoProcess.BootAsync();
        Diagnose($"Rhino is licensed in {RhinoProcess.Mode} mode.");
    }

    public async ValueTask DisposeAsync() {
        ExceptionAggregator failures = new();
        if (RhinoProcess.Ready) {
            await failures.RunAsync(static () => CheckAsync(Diagnose, "after the last test"));
            await failures.RunAsync(RhinoProcess.StopAsync);
        }
        failures.ThrowIfFaulted();
    }

    public ValueTask OnTestStartingAsync(IXunitTest test) => CheckAsync(Diagnose, $"before {test.TestDisplayName}");

    public ValueTask OnTestFinishedAsync(IXunitTest test)
        => CheckAsync(static line => TestContext.Current.TestOutputHelper?.Write(line), $"during {test.TestDisplayName}");

    private static async ValueTask CheckAsync(Action<string> write, string phase) {
        Array.ForEach(await OnMainThread(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true)), write);
        RhinoFaults.Check(phase);
    }

    private static void Diagnose(string line) => TestContext.Current.SendDiagnosticMessage(line);

    // --- [MAIN_THREAD]

    public static Task OnMainThread(Action work) => Post(new Task(work, TaskCreationOptions.RunContinuationsAsynchronously));

    public static Task<T> OnMainThread<T>(Func<T> work) => Post(new Task<T>(work, TaskCreationOptions.RunContinuationsAsynchronously));

    private static readonly ConcurrentQueue<Task> Posted = new();

    private static T Post<T>(T task) where T : Task {
        Posted.Enqueue(task);
        RunPosted();
        return task;
    }

    internal static void RunPosted() => RhinoApp.InvokeOnUiThread(static () => {
        while (Posted.TryDequeue(out Task? task))
            task.RunSynchronously();
    });
}

internal static class RhinoFaults {

    private static readonly ConcurrentQueue<Exception> Faults = new();

    internal static void Report(string source, Exception exception) => Faults.Enqueue(exception);

    internal static void Check(string phase) {
        Exception[] raised = [
            .. Enumerable.Range(0, Faults.Count).Select(static _ => Faults.TryDequeue(out Exception? fault) ? fault : null).OfType<Exception>(),
            .. RhinoProcess.TakeRefusals().Select(static refusal => new InvalidOperationException(refusal)),
        ];
        if (raised is not [])
            throw new AggregateException($"Rhino reported faults {phase}", raised);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class RhinoProcess {

    // --- [SIGNALS]

    private static readonly TaskCompletionSource Requested = Signal();
    private static readonly TaskCompletionSource Hosted = Signal();
    private static readonly TaskCompletionSource Licensed = Signal();
    private static readonly TaskCompletionSource ShutdownRequested = Signal();
    private static readonly TaskCompletionSource Stopped = Signal();

    private static TaskCompletionSource Signal() => new(TaskCreationOptions.RunContinuationsAsynchronously);

    internal static bool Ready => Hosted.Task.IsCompletedSuccessfully && Licensed.Task.IsCompletedSuccessfully;

    internal static async Task BootAsync() {
        Requested.SetResult();
        TimeSpan limit = Debugger.IsAttached ? Timeout.InfiniteTimeSpan : TimeSpan.FromMinutes(2);
        await Hosted.Task.WaitAsync(limit, TestContext.Current.CancellationToken);
        await Licensed.Task.WaitAsync(limit, TestContext.Current.CancellationToken);
    }

    internal static ValueTask StopAsync() {
        ShutdownRequested.SetResult();
        return new(Stopped.Task);
    }

    // --- [LIFETIME]

    public static RhinoMode Mode { get; } = Enum.Parse<RhinoMode>(Option(nameof(RhinoMode)));

    private static Version SdkBuild { get; } = Version.Parse(Option("RhinoSdkBuild"));

    private static string Option(string name)
        => AppContext.GetData(name) as string ?? throw new InvalidOperationException($"Runtime configuration option '{name}' is required.");

    [STAThread]
    private static int Main(string[] args) {
        int status = Run(args);
        Console.Out.Flush();
        Console.Error.Flush();
        EndProcess(status);
        return status;
    }

    private static int Run(string[] args) {
        Prepare(Option("RhinoApplication"));
        Task<int> tests = Task.Run(() => TestPlatformTestFramework.RunAsync(args, SelfRegisteredExtensions.AddSelfRegisteredExtensions));
        if (Task.WaitAny(Requested.Task, tests) is not 0 || tests.IsCompleted)
            return tests.GetAwaiter().GetResult();

        string launchDirectory = Environment.CurrentDirectory;
        DirectoryInfo? profile = null;
        try {
            ExceptionAggregator failures = new();
            failures.Run(() => {
                profile = CreateProfile();
                if (profile is not null)
                    Seed(profile);
                HostRhino(tests);
            });
            failures.Run(static () => RhinoFaults.Check(Ready ? "during shutdown" : "during startup"));
            if (failures.ToException() is { } fault)
                _ = Hosted.TrySetException(fault) || Licensed.TrySetException(fault) || Stopped.TrySetException(fault);
            else
                Stopped.SetResult();
            return tests.GetAwaiter().GetResult();
        } finally {
            try {
                Environment.CurrentDirectory = launchDirectory;
            } finally {
                profile?.Delete(recursive: true);
            }
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void HostRhino(Task<int> tests) {
        HostUtils.OnExceptionReport += RhinoFaults.Report;
        HostUtils.OnExceptionReport += static (_, _) => RhinoTestHost.RunPosted();
        RhinoApp.LicenseStateChanged += LicenseChanged;
        using RhinoCore core = new(["/batchmode", "/nosplash", .. OperatingSystem.IsWindows() ? (string[])["/notemplate"] : []], (WindowStyle)Mode);
        RhinoApp.CommandWindowCaptureEnabled = true;
        Assert.True(RhinoApp.Version.Major == SdkBuild.Major && RhinoApp.Version >= SdkBuild, $"Rhino {RhinoApp.Version} must match the major version of RhinoCommon {SdkBuild} and meet its minimum build.");
        Assert.True(
            RhinoApp.IsRunningHeadless == (Mode is RhinoMode.Headless) && RhinoApp.IsOnMainThread && RhinoApp.IsRunningUnattended,
            $"Rhino did not start in unattended {Mode} mode on the main thread.");
        if (Mode is RhinoMode.Interface && !RhinoApp.CanSave)
            RequestWindowedLicense();
        if (RhinoApp.CanSave)
            Licensed.TrySetResult();
        RhinoFaults.Check("during startup");
        Hosted.SetResult();
        Pump(core, Task.WhenAny(tests, ShutdownRequested.Task));
    }

    private static void LicenseChanged(object? sender, LicenseStateChangedEventArgs args) {
        if (args.CallingRhinoCommonAllowed)
            Licensed.TrySetResult();
        else if (Ready)
            RhinoFaults.Report(nameof(RhinoApp.LicenseStateChanged), new InvalidOperationException("Rhino no longer permits licensed operations."));
    }

    // --- [DOCUMENTS]

    public static T Viewed<T>(Func<RhinoDoc, T> body) {
        RhinoDoc doc = Untitled();
        try {
            return body(doc);
        } finally {
            doc.Modified = false;
            Close(doc);
        }
    }

    // --- [PLATFORM]

    private static partial DirectoryInfo? CreateProfile();

    private static partial void Prepare(string application);

    static partial void Seed(DirectoryInfo profile);

    static partial void RequestWindowedLicense();

    private static partial void Pump(RhinoCore core, Task tests);

    static partial void EndProcess(int status);

    internal static partial string[] TakeRefusals();

    private static partial RhinoDoc Untitled();

    private static partial void Close(RhinoDoc doc);
}
