using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Microsoft.VisualStudio.Threading;
using Rasm.Rhino.Document.Files;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;
using Rhino.Runtime.InProcess;
using Xunit;
using Xunit.MicrosoftTestingPlatform;
using Xunit.Sdk;
using Xunit.v3;

[assembly: AssemblyFixture(typeof(RhinoHost))]
[assembly: AssemblyFixture(typeof(Fixtures))]
[assembly: Parallelization(Mode = ParallelMode.None)]
[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.Rhino.Host;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RhinoHost : IAsyncLifetime, INotifyTestLifecycleAsync {

    // --- [CHECKS]

    private bool _started;

    public async ValueTask InitializeAsync() {
        await RhinoProcess.BootAsync().ConfigureAwait(false);
        _started = true;
        TestContext.Current.SendDiagnosticMessage($"Rhino is licensed in {RhinoProcess.Mode} mode.");
    }

    public async ValueTask DisposeAsync() {
        if (!_started)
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

    private sealed class TestSkin : Skin;

    public static Task<Fin<T>> RunSafeAsync<T>(IO<T> effect) => Session.RunSafeAsync(effect, TestContext.Current.CancellationToken);

    public static async Task<T> RunAsync<T>(IO<T> effect) => (await RunSafeAsync(effect).ConfigureAwait(false)).ThrowIfFail();

    public static IO<T> Bound<T>(IO<T> body) =>
        (from session in use(Session.Bind(new TestSkin(), typeof(RhinoHost)), static _ => Session.Close)
         from result in body
         select result).Bracket().OnUiThread();

    // --- [DOCUMENTS]

    public static IO<Fixture<RhinoDoc>> Document { get; } =
        from doc in IO.lift(static () => Conversions.Required(RhinoProcess.Mode switch { RhinoMode.Headless => RhinoDoc.CreateHeadless(file3dmTemplatePath: null), RhinoMode.Interface => RhinoPlatform.Untitled() })).OnUiThread()
        select new Fixture<RhinoDoc>(doc, result =>
            IO.lift(static () => RhinoFaults.Current.Pending)
                .Bind(pending => when(result is TestResult.Failed || pending, Attached(doc)).As())
                .Finally(Released(doc)).OnUiThread());

    public static IO<T> Headless<T>(Func<RhinoDoc, IO<T>> body) => Documents.With(new DocumentSource.Headless(None), doc => body(doc).OnUiThread());

    public static (bool Valid, string Log) Audit(RhinoDoc doc) {
        using TextLog log = new();
        return (doc.Audit(log, attemptRepair: false), log.ToString());
    }

    private static IO<Unit> Released(RhinoDoc doc) => IO.lift(() => RhinoPlatform.Close(doc, "test"));

    private static IO<Unit> Attached(RhinoDoc doc) =>
        (from folder in use(static () => Directory.CreateTempSubdirectory(), static folder => IO.lift(() => folder.Delete(recursive: true)))
         let file = Path.Combine(folder.FullName, $"{doc.RuntimeSerialNumber}.3dm")
         from written in Products.Accepted(() => doc.Write3dmFile(file, new FileWriteOptions { SuppressDialogBoxes = true }))
         from attached in IO.lift(() => TestContext.Current.AddAttachment(Path.GetFileName(file), File.ReadAllBytes(file)))
         select unit).Bracket();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class RhinoProcess {

    // --- [LIFETIME]

    private const string HostKind = "test";

    private static readonly ManualResetEventSlim s_requested = new();
    private static readonly RhinoStartup s_booted = new();
    private static readonly TaskCompletionSource s_shutdownRequested = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static readonly TaskCompletionSource s_stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);

    public static RhinoMode Mode => RhinoPlatform.Mode;

    [STAThread]
    private static int Main(string[] args) {
        IDisposable? lease = null;
        bool nativeStartupAttempted = false;
        try {
            int status;
            using (RhinoPlatform.Prepare(RhinoPlatform.Option("RhinoApplication"), "rasm-rhino-", HostKind)) {
                using JoinableTaskContext mainThread = new();
                JoinableTask<int> tests = mainThread.Factory.RunAsync(() => Task.Run(() => TestPlatformTestFramework.RunAsync(args, TestExtensions.AddSelfRegisteredExtensions), CancellationToken.None));
                using WaitHandle completed = ((IAsyncResult)tests.Task).AsyncWaitHandle;
                if (WaitHandle.WaitAny([s_requested.WaitHandle, completed]) is 0)
                    nativeStartupAttempted = RunOnMainThread(tests.Task, out lease);
                status = tests.Join(CancellationToken.None);
            }
            if (nativeStartupAttempted) {
                Console.Out.Flush();
                Console.Error.Flush();
                RhinoPlatform.EndHostedProcess(status);
            }
            return status;
        } finally {
            lease?.Dispose();
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static bool RunOnMainThread(Task<int> tests, out IDisposable? lease) {
        try {
            lease = RhinoPlatform.Reserve(HostKind);
        } catch (Exception error) when (s_booted.Failed(error)) {
            lease = null;
            return false;
        }
        ExceptionAggregator failures = new();
        failures.Run(() => {
            HostUtils.OnExceptionReport += RhinoFaults.Current.Reported;
            RhinoApp.LicenseStateChanged += s_booted.LicenseChanged;
            try {
                string[] arguments = OperatingSystem.IsMacOS() ? ["/batchmode", "/nosplash"] : ["/batchmode", "/nosplash", "/notemplate"];
                using RhinoCore core = new(arguments, Mode switch {
                    RhinoMode.Headless => WindowStyle.NoWindow,
                    RhinoMode.Interface => WindowStyle.Hidden,
                });
                RhinoApp.CommandWindowCaptureEnabled = true;
                Version hostBuild = RhinoApp.Version;
                if (hostBuild.Major != RhinoPlatform.SdkBuild.Major || hostBuild < RhinoPlatform.SdkBuild)
                    throw new InvalidOperationException($"Rhino {hostBuild} must match the major version of RhinoCommon {RhinoPlatform.SdkBuild} and meet its minimum build.");
                if (RhinoApp.IsRunningHeadless != (Mode is RhinoMode.Headless) || !RhinoApp.IsOnMainThread || !RhinoApp.IsRunningUnattended)
                    throw new InvalidOperationException($"Rhino did not start in unattended {Mode} mode on the main thread.");
                if (!RhinoApp.CanSave && Mode is RhinoMode.Interface)
                    RhinoPlatform.RequestWindowedLicense();
                RhinoFaults.Current.Check("during startup");
                s_booted.Initialized(RhinoApp.CanSave);
                RhinoPlatform.Pump(core, Task.WhenAny(tests, s_shutdownRequested.Task), HostKind);
            } finally {
                RhinoApp.LicenseStateChanged -= s_booted.LicenseChanged;
                HostUtils.OnExceptionReport -= RhinoFaults.Current.Reported;
            }
        });
        failures.Run(static () => RhinoFaults.Current.Check(s_booted.Ready ? "during shutdown" : "during startup"));
        try {
            failures.ThrowIfFaulted();
            s_stopped.SetResult();
        } catch (Exception error) when (s_booted.Failed(error)) {
        } catch (Exception error) when (s_shutdownRequested.Task.IsCompleted) {
            s_stopped.SetException(error);
        }
        return true;
    }

    internal static Task BootAsync() {
        s_requested.Set();
        TimeSpan startup = Debugger.IsAttached ? Timeout.InfiniteTimeSpan : TimeSpan.FromMinutes(2);
        return s_booted.WaitAsync(startup, TestContext.Current.CancellationToken);
    }

    internal static ValueTask StopAsync() {
        s_shutdownRequested.SetResult();
        return new(s_stopped.Task);
    }
}
