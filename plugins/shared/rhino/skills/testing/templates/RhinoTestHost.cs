using System.Collections.Concurrent;
using System.Collections.Immutable;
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

public sealed class RhinoTestHost : IAsyncLifetime, INotifyTestLifecycleAsync {
    private static readonly ConcurrentQueue<Task> s_posted = new();
    private static ImmutableQueue<Exception> s_faults = ImmutableQueue<Exception>.Empty;

    public async ValueTask InitializeAsync() {
        await RhinoProcess.BootAsync();
        Diagnose($"Rhino is licensed in {RhinoProcess.Mode} mode.");
    }

    public ValueTask OnTestStartingAsync(IXunitTest test) => CheckAsync(Diagnose, $"before {test.TestDisplayName}");

    public ValueTask OnTestFinishedAsync(IXunitTest test)
        => CheckAsync(static line => TestContext.Current.TestOutputHelper?.Write(line), $"during {test.TestDisplayName}");

    private static async ValueTask CheckAsync(Action<string> write, string phase) {
        Array.ForEach(await OnMainThread(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true)), write);
        Check(phase);
    }

    private static void Diagnose(string line) => TestContext.Current.SendDiagnosticMessage(line);

    public static Task OnMainThread(Action work) => Post(new Task(work, TaskCreationOptions.RunContinuationsAsynchronously));

    public static Task<T> OnMainThread<T>(Func<T> work) => Post(new Task<T>(work, TaskCreationOptions.RunContinuationsAsynchronously));

    private static T Post<T>(T task) where T : Task {
        s_posted.Enqueue(task);
        RunPosted();
        return task;
    }

    internal static void OnExceptionReport(string _, Exception error) {
        Report(error);
        RunPosted();
    }

    private static void RunPosted() => RhinoApp.InvokeOnUiThread(static () => {
        while (s_posted.TryDequeue(out Task? task))
            task.RunSynchronously();
    });

    internal static void Report(Exception exception) => ImmutableInterlocked.Enqueue(ref s_faults, exception);

    internal static void Check(string phase) {
        Exception[] raised = [
            .. Interlocked.Exchange(ref s_faults, ImmutableQueue<Exception>.Empty),
            .. RhinoProcess.TakeRefusals().Select(static refusal => new InvalidOperationException(refusal)),
        ];
        if (raised is not [])
            throw new AggregateException($"Rhino reported faults {phase}", raised);
    }

    public async ValueTask DisposeAsync() {
        ExceptionAggregator failures = new();
        if (RhinoProcess.Ready) {
            await failures.RunAsync(static () => CheckAsync(Diagnose, "after the last test"));
            await failures.RunAsync(RhinoProcess.StopAsync);
        }
        failures.ThrowIfFaulted();
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public static partial class RhinoProcess {
    private static readonly TaskCompletionSource Requested = Signal();
    private static readonly TaskCompletionSource Hosted = Signal();
    private static readonly TaskCompletionSource Licensed = Signal();
    private static readonly TaskCompletionSource ShutdownRequested = Signal();
    private static readonly TaskCompletionSource Stopped = Signal();

    public static RhinoMode Mode { get; } = Enum.Parse<RhinoMode>(Option(nameof(RhinoMode)));

    private static Version SdkBuild { get; } = Version.Parse(Option("RhinoSdkBuild"));

    private static TaskCompletionSource Signal() => new(TaskCreationOptions.RunContinuationsAsynchronously);

    private static string Option(string name)
        => AppContext.GetData(name) as string ?? throw new InvalidOperationException($"Runtime configuration option '{name}' is required.");

    // --- [LIFECYCLE]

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

    [STAThread]
    private static int Main(string[] args) {
        int status = Run(Option("RhinoApplication"), args);
        Console.Out.Flush();
        Console.Error.Flush();
        EndProcess(status);
        return status;
    }

    private static int RunTests(string[] args, Action? seed = null) {
        Task<int> tests = Task.Run(() => TestPlatformTestFramework.RunAsync(args, SelfRegisteredExtensions.AddSelfRegisteredExtensions));
        if (Task.WaitAny(Requested.Task, tests) is 0 && !tests.IsCompleted) {
            ExceptionAggregator failures = new();
            failures.Run(() => {
                seed?.Invoke();
                HostRhino(tests, failures);
            });
            failures.Run(static () => RhinoTestHost.Check(Ready ? "during shutdown" : "during startup"));
            if (failures.ToException() is { } fault)
                _ = Hosted.TrySetException(fault) || Licensed.TrySetException(fault) || Stopped.TrySetException(fault);
            else
                Stopped.SetResult();
        }
        return tests.GetAwaiter().GetResult();
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void HostRhino(Task tests, ExceptionAggregator failures) {
        RhinoCore? core = null;
        failures.Run(() => {
            HostUtils.OnExceptionReport += RhinoTestHost.OnExceptionReport;
            RhinoApp.LicenseStateChanged += LicenseChanged;
            core = new(["/batchmode", "/nosplash", .. OperatingSystem.IsWindows() ? (string[])["/notemplate"] : []], (WindowStyle)Mode);
            RhinoApp.CommandWindowCaptureEnabled = true;
            Version build = RhinoApp.Version;
            Assert.True(build.Major == SdkBuild.Major && build >= SdkBuild, $"Rhino {build} must match the major version of RhinoCommon {SdkBuild} and meet its minimum build.");
            Assert.True(
                RhinoApp.IsRunningHeadless == (Mode is RhinoMode.Headless) && RhinoApp.IsOnMainThread && RhinoApp.IsRunningUnattended,
                $"Rhino did not start in unattended {Mode} mode on the main thread.");
            if (Mode is RhinoMode.Interface && !RhinoApp.CanSave)
                RequestWindowedLicense();
            if (RhinoApp.CanSave)
                Licensed.TrySetResult();
            RhinoTestHost.Check("during startup");
            Hosted.SetResult();
            Pump(core, Task.WhenAny(tests, ShutdownRequested.Task));
        });
        failures.Run(static () => RhinoApp.LicenseStateChanged -= LicenseChanged);
        failures.Run(() => core?.Dispose());
        failures.Run(static () => HostUtils.OnExceptionReport -= RhinoTestHost.OnExceptionReport);
    }

    private static void LicenseChanged(object? sender, LicenseStateChangedEventArgs args) {
        if (args.CallingRhinoCommonAllowed)
            Licensed.TrySetResult();
        else if (Ready)
            RhinoTestHost.Report(new InvalidOperationException("Rhino no longer permits licensed operations."));
    }

    static partial void RequestWindowedLicense();

    static partial void EndProcess(int status);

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
}
