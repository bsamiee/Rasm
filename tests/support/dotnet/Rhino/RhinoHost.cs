using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Microsoft.VisualStudio.Threading;
using Rasm.Rhino;
using Rasm.Rhino.Document.Files;
using Rasm.Testing;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;
using Rhino.Runtime.InProcess;
using Xunit;
using Xunit.Sdk;
using Xunit.v3;
using Xunit.MicrosoftTestingPlatform;

[assembly: AssemblyFixture(typeof(RhinoHost))]
[assembly: AssemblyFixture(typeof(Fixtures))]
[assembly: Parallelization(Mode = ParallelMode.None)]
[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.Testing.Rhino;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RhinoMode {
    Headless = 0,
    Interface = 1,
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RhinoHost : IAsyncLifetime, INotifyTestLifecycleAsync {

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

    public async ValueTask OnTestStartingAsync(IXunitTest test) =>
        await CheckAsync(static line => TestContext.Current.SendDiagnosticMessage(line), $"before {test.TestDisplayName}").ConfigureAwait(false);

    public async ValueTask OnTestFinishedAsync(IXunitTest test) =>
        await CheckAsync(static line => TestContext.Current.TestOutputHelper?.Write(line), $"during {test.TestDisplayName}").ConfigureAwait(false);

    private static async ValueTask CheckAsync(Action<string> write, string phase) {
        toSeq(await IO.lift(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true)).OnUiThread().RunAsync(CancellationToken.None).ConfigureAwait(false)).Iter(write);
        RhinoFaults.Current.Check(phase);
    }

    // --- [EFFECTS]

    public static Task<Fin<T>> RunSafeAsync<T>(IO<T> effect) => Session.RunSafeAsync(effect, TestContext.Current.CancellationToken);

    public static async Task<T> RunAsync<T>(IO<T> effect) => (await RunSafeAsync(effect).ConfigureAwait(false)).ThrowIfFail();

    // --- [DOCUMENTS]

    public static IO<Fixture<RhinoDoc>> Document { get; } =
        from doc in IO.lift(static () => Conversions.Required(RhinoProcess.Mode switch { RhinoMode.Headless => RhinoDoc.CreateHeadless(file3dmTemplatePath: null), RhinoMode.Interface => RhinoProcess.Untitled() })).OnUiThread()
        select new Fixture<RhinoDoc>(doc, result =>
            IO.lift(static () => RhinoFaults.Current.Pending)
                .Bind(pending => when(result is TestResult.Failed || pending, Attached(doc)).As())
                .Finally(Released(doc)).OnUiThread());

    public static IO<T> Headless<T>(Func<RhinoDoc, IO<T>> body) => Documents.With(new DocumentSource.Headless(None), doc => body(doc).OnUiThread());

    public static (bool Valid, string Log) Audit(RhinoDoc doc) {
        using TextLog log = new();
        return (doc.Audit(log, attemptRepair: false), log.ToString());
    }

    private static IO<Unit> Released(RhinoDoc doc) => IO.lift(() => RhinoProcess.Close(doc));

    private static IO<Unit> Attached(RhinoDoc doc) =>
        (from folder in use(static () => Directory.CreateTempSubdirectory(), static folder => IO.lift(() => folder.Delete(recursive: true)))
         let file = Path.Combine(folder.FullName, $"{doc.RuntimeSerialNumber}.3dm")
         from written in Products.Accepted(() => doc.Write3dmFile(file, new FileWriteOptions { SuppressDialogBoxes = true }))
         from attached in IO.lift(() => TestContext.Current.AddAttachment(Path.GetFileName(file), File.ReadAllBytes(file)))
         select unit).Bracket();
}

internal sealed class RhinoFaults {

    internal static RhinoFaults Current { get; } = new();

    private int seen;
    private ImmutableArray<Exception> faults = [];

    internal bool Pending => !faults.IsEmpty;

    internal void Reported(string source, Exception exception) =>
        ImmutableInterlocked.Update(ref faults, static (held, raised) => held.Add(raised), new InvalidOperationException(source, exception));

    internal void Check(string phase) {
        Seq<string> logged = Environment.GetEnvironmentVariable("RASM_RHINO_ALERTS") is { } path && File.Exists(path) ? toSeq(File.ReadAllLines(path)) : [];
        Seq<Exception> refused = logged.Skip(Interlocked.Exchange(ref seen, logged.Count)).Map(static alert => (Exception)new InvalidOperationException(alert));
        Seq<Exception> raised = toSeq(ImmutableInterlocked.InterlockedExchange(ref faults, [])) + refused;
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
                JoinableTask<int> tests = mainThread.Factory.RunAsync(() => Task.Run(() => TestPlatformTestFramework.RunAsync(args, TestExtensions.AddSelfRegisteredExtensions), CancellationToken.None));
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
                });
                RhinoApp.CommandWindowCaptureEnabled = true;
                Version hostBuild = RhinoApp.Version;
                if (hostBuild.Major != SdkBuild.Major || hostBuild < SdkBuild)
                    throw new InvalidOperationException($"Rhino {hostBuild} must match the major version of RhinoCommon {SdkBuild} and meet its minimum build.");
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

    static partial void RequestWindowedLicense();

    private static partial void Pump(RhinoCore core, Task tests);

    static partial void EndHostedProcess(int status);

    internal static partial RhinoDoc? Untitled();

    internal static partial void Close(RhinoDoc doc);
}
