using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using Microsoft.VisualStudio.Threading;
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

internal enum RhinoMode {
    Headless,
    Interface,
}

internal sealed class RhinoTestHost : IAsyncLifetime, INotifyTestLifecycleAsync {
    private static readonly ConcurrentQueue<Task> s_posted = new();
    private static readonly ConcurrentQueue<Exception> s_faults = new();

    public async ValueTask InitializeAsync() {
        await RhinoProcess.BootAsync(TestContext.Current.CancellationToken).ConfigureAwait(false);
        Diagnose($"Rhino is licensed in {RhinoProcess.Mode} mode.");
    }

    public ValueTask OnTestStartingAsync(IXunitTest test) => CheckAsync(Diagnose, $"before {test.TestDisplayName}");

    public ValueTask OnTestFinishedAsync(IXunitTest test)
        => CheckAsync(static line => TestContext.Current.TestOutputHelper?.Write(line), $"during {test.TestDisplayName}");

    private static async ValueTask CheckAsync(Action<string> write, string phase) {
        Array.ForEach(await OnMainThreadAsync(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true)).ConfigureAwait(false), write);
        Check(phase);
    }

    private static void Diagnose(string line) => TestContext.Current.SendDiagnosticMessage(line);

    internal static Task OnMainThreadAsync(Action work) => Post(new Task(work, TaskCreationOptions.RunContinuationsAsynchronously));

    internal static Task<T> OnMainThreadAsync<T>(Func<T> work) => Post(new Task<T>(work, TaskCreationOptions.RunContinuationsAsynchronously));

    private static T Post<T>(T task) where T : Task {
        s_posted.Enqueue(task);
        RunPosted();
        return task;
    }

    internal static void OnExceptionReport(string source, Exception error) {
        Report(new InvalidOperationException(source, error));
        RunPosted();
    }

    private static void RunPosted() => RhinoApp.InvokeOnUiThread(static () => {
        foreach (Task task in Drain(s_posted))
            task.RunSynchronously();
    });

    private static IEnumerable<T> Drain<T>(ConcurrentQueue<T> queue) {
        while (queue.TryDequeue(out T? item))
            yield return item;
    }

    internal static void Report(Exception exception) => s_faults.Enqueue(exception);

    internal static void Check(string phase) {
        Exception[] raised = [
            .. Drain(s_faults),
            .. RhinoProcess.TakeRefusals().Select(static refusal => new InvalidOperationException(refusal)),
        ];
        if (raised is not [])
            throw new AggregateException($"Rhino reported faults {phase}", raised);
    }

    public async ValueTask DisposeAsync() {
        ExceptionAggregator failures = new();
        if (RhinoProcess.Ready) {
            await failures.RunAsync(static () => CheckAsync(Diagnose, "after the last test")).ConfigureAwait(false);
            await failures.RunAsync(RhinoProcess.StopAsync).ConfigureAwait(false);
        }

        failures.ThrowIfFaulted();
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static partial class RhinoProcess {
    private static readonly AsyncManualResetEvent s_requested = new();
    private static readonly TaskCompletionSource s_licensed = Signal();
    private static readonly TaskCompletionSource s_shutdownRequested = Signal();
    private static readonly TaskCompletionSource s_stopped = Signal();
    private static readonly Lazy<DirectoryInfo> s_home = new(static () => Directory.CreateTempSubdirectory("rhino-"));

    internal static RhinoMode Mode { get; } = Enum.Parse<RhinoMode>(Option(nameof(RhinoMode)));

    private static Version SdkBuild { get; } = Version.Parse(Option("RhinoSdkBuild"));

    private static TaskCompletionSource Signal() => new(TaskCreationOptions.RunContinuationsAsynchronously);

    private static string Option(string name)
        => AppContext.GetData(name) as string ?? throw new InvalidOperationException($"Runtime configuration option '{name}' is required.");

    // --- [LIFECYCLE]

    internal static bool Ready => s_licensed.Task.IsCompletedSuccessfully;

    internal static Task BootAsync(CancellationToken cancellation) {
        s_requested.Set();
        TimeSpan limit = Debugger.IsAttached ? Timeout.InfiniteTimeSpan : TimeSpan.FromMinutes(2);
        return s_licensed.Task.WaitAsync(limit, TimeProvider.System, cancellation);
    }

    internal static ValueTask StopAsync() {
        s_shutdownRequested.SetResult();
        return new(s_stopped.Task);
    }

    [STAThread]
    private static int Main(string[] args) {
        Prepare(Option("RhinoApplication"));
        using JoinableTaskContext mainThread = new();
        JoinableTask<int> tests = mainThread.Factory.RunAsync(() => Task.Run(
            () => TestPlatformTestFramework.RunAsync(args, SelfRegisteredExtensions.AddSelfRegisteredExtensions), CancellationToken.None));
        _ = mainThread.Factory.Run(() => Task.WhenAny(s_requested.WaitAsync(CancellationToken.None), tests.JoinAsync(CancellationToken.None)));
        if (tests.Task.IsCompleted)
            return tests.Join(CancellationToken.None);

        string launchDirectory = Environment.CurrentDirectory;
        ExceptionAggregator failures = new();
        failures.Run(() => {
            Environment.CurrentDirectory = s_home.Value.FullName;
            HostRhino(tests.Task, failures, Seed(s_home.Value));
        });
        failures.Run(static () => RhinoTestHost.Check(Ready ? "during shutdown" : "during startup"));
        if (failures.ToException() is { } fault)
            _ = s_licensed.TrySetException(fault) || s_stopped.TrySetException(fault);
        else
            s_stopped.SetResult();

        bool stranded = failures.HasExceptions && Ready && !s_shutdownRequested.Task.IsCompleted && !tests.Task.IsCompleted;
        int result = stranded ? 1 : failures.Run(() => tests.Join(CancellationToken.None), defaultValue: 1);
        failures.Run(() => {
            Environment.CurrentDirectory = launchDirectory;
            if (s_home.IsValueCreated)
                s_home.Value.Delete(recursive: true);
        });
        if (failures.ToException() is { } reported)
            Console.Error.WriteLine(reported);
        int status = result is 0 && failures.HasExceptions ? 1 : result;
        Console.Out.Flush();
        Console.Error.Flush();
        EndProcess(status);
        return status;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void HostRhino(Task tests, ExceptionAggregator failures, string[] arguments) {
        RhinoCore? core = null;
        Lock gate = new();
        bool? allowed = null;
        bool initialized = false;
        failures.Run(() => {
            HostUtils.OnExceptionReport += RhinoTestHost.OnExceptionReport;
            RhinoApp.LicenseStateChanged += LicenseChanged;
            core = new(["/batchmode", "/nosplash", .. arguments], Mode switch {
                RhinoMode.Headless => WindowStyle.NoWindow,
                RhinoMode.Interface => WindowStyle.Hidden,
                _ => throw new InvalidOperationException($"Unknown Rhino mode: {Mode}."),
            });
            RhinoApp.CommandWindowCaptureEnabled = true;
            Version build = RhinoApp.Version;
            Assert.True(build.Major == SdkBuild.Major && (build.Minor, build.Build).CompareTo((SdkBuild.Minor, SdkBuild.Build)) >= 0,
                $"Rhino {build} must match the major version of RhinoCommon {SdkBuild} and meet its minimum build.");
            Assert.True(
                RhinoApp.IsRunningHeadless == (Mode is RhinoMode.Headless) && RhinoApp.IsOnMainThread && RhinoApp.IsRunningUnattended,
                $"Rhino did not start in unattended {Mode} mode on the main thread.");
            if (Mode is RhinoMode.Interface && !RhinoApp.CanSave)
                RequestWindowedLicense();
            RhinoTestHost.Check("during startup");
            bool canSave = RhinoApp.CanSave;
            lock (gate) {
                initialized = true;
                if (allowed ?? canSave)
                    s_licensed.TrySetResult();
            }

            Pump(core, Task.WhenAny(tests, s_shutdownRequested.Task));
        });
        failures.Run(() => RhinoApp.LicenseStateChanged -= LicenseChanged);
        failures.Run(() => core?.Dispose());
        failures.Run(static () => HostUtils.OnExceptionReport -= RhinoTestHost.OnExceptionReport);

        void LicenseChanged(object? sender, LicenseStateChangedEventArgs args) {
            lock (gate) {
                allowed = args.CallingRhinoCommonAllowed;
                if (initialized && allowed.Value)
                    s_licensed.TrySetResult();
                else if (Ready)
                    RhinoTestHost.Report(new InvalidOperationException("Rhino no longer permits licensed operations."));
            }
        }
    }

    private static partial void Pump(RhinoCore core, Task tests);

    static partial void RequestWindowedLicense();

    static partial void EndProcess(int status);

    // --- [DOCUMENTS]

    internal static T Viewed<T>(Func<RhinoDoc, T> body) {
        using RhinoDoc doc = Untitled();
        uint serial = doc.RuntimeSerialNumber;
        try {
            return body(doc);
        } finally {
            if (RhinoDoc.FromRuntimeSerialNumber(serial) is { } live)
                Close(live);
        }
    }
}
