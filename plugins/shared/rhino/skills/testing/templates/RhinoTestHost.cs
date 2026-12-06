using System.Collections.Immutable;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Microsoft.VisualStudio.Threading;
using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.InProcess;
using Xunit;
using Xunit.Sdk;
using Xunit.v3;
using Xunit.MicrosoftTestingPlatform;

[assembly: AssemblyFixture(typeof(Tests.RhinoTestHost))]
[assembly: Parallelization(Mode = ParallelMode.None)]
[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Tests;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RhinoMode {
    Headless = 0,
    Interface = 1,
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RhinoTestHost : IAsyncLifetime, INotifyTestLifecycleAsync {

    // --- [CHECKS]

    private bool started;

    public async ValueTask InitializeAsync() {
        await RhinoProcess.BootAsync().ConfigureAwait(false);
        started = true;
        TestContext.Current.SendDiagnosticMessage($"Rhino is licensed in {RhinoProcess.Mode} mode.");
    }

    public async ValueTask DisposeAsync() {
        if (!started)
            return;

        ExceptionAggregator failures = new();
        await failures.RunAsync(static () => CheckAsync(static line => TestContext.Current.SendDiagnosticMessage(line), "after the last test")).ConfigureAwait(false);
        await failures.RunAsync(RhinoProcess.StopAsync).ConfigureAwait(false);
        failures.ThrowIfFaulted();
    }

    public ValueTask OnTestStartingAsync(IXunitTest test) =>
        CheckAsync(static line => TestContext.Current.SendDiagnosticMessage(line), $"before {test.TestDisplayName}");

    public ValueTask OnTestFinishedAsync(IXunitTest test) =>
        CheckAsync(static line => TestContext.Current.TestOutputHelper?.Write(line), $"during {test.TestDisplayName}");

    private static async ValueTask CheckAsync(Action<string> write, string phase) {
        foreach (string line in await OnMainThread(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true)).ConfigureAwait(false))
            write(line);
        RhinoFaults.Current.Check(phase);
    }

    // --- [MAIN_THREAD]

    public static Task OnMainThread(Action work) => OnMainThread(() => {
        work();
        return true;
    });

    public static Task<T> OnMainThread<T>(Func<T> work) {
        TaskCompletionSource<T> done = new(TaskCreationOptions.RunContinuationsAsynchronously);
        RhinoApp.InvokeOnUiThread(() => {
            try {
                done.SetResult(work());
            } catch (Exception exception) {
                done.SetException(exception);
            }
        });
        return done.Task;
    }
}

internal sealed class RhinoFaults {

    internal static RhinoFaults Current { get; } = new();

    private int seen;
    private ImmutableArray<Exception> faults = [];

    internal void Reported(string source, Exception exception) =>
        ImmutableInterlocked.Update(ref faults, static (held, raised) => held.Add(raised), new InvalidOperationException(source, exception));

    internal void Check(string phase) {
        string[] logged = Environment.GetEnvironmentVariable("RHINO_TEST_ALERTS") is { } path && File.Exists(path) ? File.ReadAllLines(path) : [];
        IEnumerable<Exception> refused = logged.Skip(Interlocked.Exchange(ref seen, logged.Length)).Select(static alert => new InvalidOperationException(alert));
        ImmutableArray<Exception> raised = ImmutableInterlocked.InterlockedExchange(ref faults, []).AddRange(refused);
        if (!raised.IsEmpty)
            throw new AggregateException($"Rhino reported faults {phase}", raised);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class RhinoProcess {

    // --- [LIFETIME]

    private static readonly ManualResetEventSlim Requested = new();
    private static readonly Startup Booted = new();
    private static readonly TaskCompletionSource ShutdownRequested = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static readonly TaskCompletionSource Stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);

    public static RhinoMode Mode { get; } = Enum.Parse<RhinoMode>(Option(nameof(RhinoMode)));

    private static Version SdkBuild { get; } = Version.Parse(Option("RhinoSdkBuild"));

    private static string Option(string name) =>
        AppContext.GetData(name) as string is { Length: > 0 } value
            ? value
            : throw new InvalidOperationException($"Runtime configuration option '{name}' is required.");

    [STAThread]
    private static int Main(string[] args) {
        IDisposable? lease = null;
        bool nativeStartupAttempted = false;
        try {
            int status;
            using (Prepare(Option("RhinoApplication"))) {
                using JoinableTaskContext mainThread = new();
                JoinableTask<int> tests = mainThread.Factory.RunAsync(() => Task.Run(() => TestPlatformTestFramework.RunAsync(args, SelfRegisteredExtensions.AddSelfRegisteredExtensions), CancellationToken.None));
                using WaitHandle completed = ((IAsyncResult)tests.Task).AsyncWaitHandle;
                if (WaitHandle.WaitAny([Requested.WaitHandle, completed]) is 0)
                    nativeStartupAttempted = RunOnMainThread(tests.Task, out lease);
                status = tests.Join(CancellationToken.None);
            }
            if (nativeStartupAttempted) {
                Console.Out.Flush();
                Console.Error.Flush();
                EndHostedProcess(status);
            }
            return status;
        } finally {
            lease?.Dispose();
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static bool RunOnMainThread(Task<int> tests, out IDisposable? lease) {
        try {
            lease = Reserve();
        } catch (Exception error) when (Booted.Failed(error)) {
            lease = null;
            return false;
        }
        ExceptionAggregator failures = new();
        failures.Run(() => {
            HostUtils.OnExceptionReport += RhinoFaults.Current.Reported;
            RhinoApp.LicenseStateChanged += Booted.LicenseChanged;
            try {
                string[] arguments = OperatingSystem.IsMacOS() ? ["/batchmode", "/nosplash"] : ["/batchmode", "/nosplash", "/notemplate"];
                using RhinoCore core = new(arguments, Mode switch {
                    RhinoMode.Headless => WindowStyle.NoWindow,
                    RhinoMode.Interface => WindowStyle.Hidden,
                    _ => throw new InvalidOperationException($"Unsupported Rhino test mode {Mode}."),
                });
                RhinoApp.CommandWindowCaptureEnabled = true;
                if (RhinoApp.Version < SdkBuild)
                    throw new InvalidOperationException($"Rhino {RhinoApp.Version} is older than RhinoCommon {SdkBuild}, which the tests compile against.");
                if (RhinoApp.IsRunningHeadless != (Mode is RhinoMode.Headless) || !RhinoApp.IsOnMainThread || !RhinoApp.IsRunningUnattended)
                    throw new InvalidOperationException($"Rhino did not start in unattended {Mode} mode on the main thread.");
                if (!RhinoApp.CanSave && Mode is RhinoMode.Interface)
                    RequestWindowedLicense();
                RhinoFaults.Current.Check("during startup");
                Booted.Initialized(RhinoApp.CanSave);
                Pump(core, Task.WhenAny(tests, ShutdownRequested.Task));
            } finally {
                RhinoApp.LicenseStateChanged -= Booted.LicenseChanged;
                HostUtils.OnExceptionReport -= RhinoFaults.Current.Reported;
            }
        });
        failures.Run(static () => RhinoFaults.Current.Check(Booted.Ready ? "during shutdown" : "during startup"));
        try {
            failures.ThrowIfFaulted();
            Stopped.SetResult();
        } catch (Exception error) when (Booted.Failed(error)) {
        } catch (Exception error) when (ShutdownRequested.Task.IsCompleted) {
            Stopped.SetException(error);
        }
        return true;
    }

    internal static Task BootAsync() {
        Requested.Set();
        TimeSpan startup = Debugger.IsAttached ? Timeout.InfiniteTimeSpan : TimeSpan.FromMinutes(2);
        return Booted.WaitAsync(startup, TestContext.Current.CancellationToken);
    }

    internal static ValueTask StopAsync() {
        ShutdownRequested.SetResult();
        return new(Stopped.Task);
    }

    private sealed class Startup {

        private readonly TaskCompletionSource completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private readonly Lock sync = new();
        private bool initialized;
        private bool? allowed;

        internal bool Ready => completion.Task.IsCompletedSuccessfully;

        internal void Initialized(bool canSave) {
            lock (sync) {
                initialized = true;
                allowed ??= canSave;
                SignalIfReady();
            }
        }

        internal void LicenseChanged(object? sender, LicenseStateChangedEventArgs args) {
            lock (sync) {
                bool authorized = args.CallingRhinoCommonAllowed;
                allowed = authorized;
                if (!authorized && Ready)
                    RhinoFaults.Current.Reported(nameof(RhinoApp.LicenseStateChanged), new InvalidOperationException("Rhino no longer permits licensed operations."));
                SignalIfReady();
            }
        }

        internal bool Failed(Exception error) => completion.TrySetException(error);

        internal Task WaitAsync(TimeSpan timeout, CancellationToken cancellation) =>
            completion.Task.WaitAsync(timeout, TimeProvider.System, cancellation);

        private void SignalIfReady() {
            if (initialized && allowed is true)
                completion.TrySetResult();
        }
    }

    // --- [PLATFORM]

    private static partial IDisposable? Prepare(string application);

    private static partial IDisposable? Reserve();

    static unsafe partial void RequestWindowedLicense();

    private static partial void Pump(RhinoCore core, Task tests);

    static partial void EndHostedProcess(int status);

    public static partial RhinoDoc? Untitled();

    public static partial void Close(RhinoDoc doc);
}
