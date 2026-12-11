using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.ExceptionServices;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Configs;
using BenchmarkDotNet.ConsoleArguments;
using BenchmarkDotNet.ConsoleArguments.ListBenchmarks;
using BenchmarkDotNet.Filters;
using Microsoft.VisualStudio.Threading;
using Rasm.Benchmarking;
using Rasm.Rhino.Document.Files;
using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.InProcess;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.Rhino.Host;

// --- [SERVICES] ------------------------------------------------------------------------

public static class RhinoBenchHost {

    // --- [TOOLCHAIN]

    internal static IConfig CreateConfig(CommandLineOptions? options, string launchDirectory) {
        string artifactsPath = BenchmarkEntry.ResolveArtifactsPath(typeof(RhinoBenchProcess).Assembly, launchDirectory);
        ManualConfig config = options is { BaseJob: { Length: > 0 } name } && !name.Equals("default", StringComparison.OrdinalIgnoreCase)
            ? BenchmarkConfigs.RhinoMainThread(artifactsPath, BenchmarkEntry.ParseArguments(["--job", name]).Config?.GetJobs().Single()
                ?? throw new InvalidOperationException($"Could not resolve benchmark job '{name}'."))
            : BenchmarkConfigs.RhinoMainThread(artifactsPath);
        return config.AddFilter(new SimpleFilter(static benchmark =>
            (RhinoBenchProcess.Mode is not RhinoMode.Headless || !benchmark.Descriptor.HasCategory(nameof(RhinoMode.Interface))) &&
            (OperatingSystem.IsMacOS() || !benchmark.Descriptor.HasCategory("macOS"))));
    }

    // --- [EFFECTS]

    public static Fin<T> RunSafe<T>(IO<T> effect) => Session.RunSafe(effect, CancellationToken.None);

    public static T Run<T>(IO<T> effect) => RunSafe(effect).ThrowIfFail();

    public static T OnUiThread<T>(Func<T> body) => Run(IO.lift(body).OnUiThread());

    public static Unit OnUiThread(Action body) => Run(IO.lift(body).OnUiThread());

    // --- [DOCUMENTS]

    private static IO<RhinoDoc> CreateDocument =>
        IO.lift(static () => Conversions.Required(RhinoBenchProcess.Mode switch {
            RhinoMode.Headless => RhinoDoc.CreateHeadless(file3dmTemplatePath: null),
            RhinoMode.Interface => RhinoPlatform.Untitled(),
        }));

    public static RhinoDoc OpenDocument() => Run(CreateDocument.OnUiThread());

    public static RhinoDoc OpenHeadlessDocument() =>
        Run(IO.lift(static () => Conversions.Required(RhinoDoc.CreateHeadless(file3dmTemplatePath: null))).OnUiThread());

    public static Unit CloseDocument(RhinoDoc doc) =>
        Run(IO.lift(() => RhinoPlatform.Close(doc, "benchmark")).OnUiThread());

    public static T WithDocument<T>(Func<RhinoDoc, T> body) =>
        Run(use(CreateDocument, static doc => IO.lift(() => RhinoPlatform.Close(doc, "benchmark")))
            .Bind(doc => IO.lift(() => body(doc)))
            .Bracket()
            .OnUiThread());

    public static T WithHeadlessDocument<T>(Func<RhinoDoc, T> body) =>
        Run(Documents.With(new DocumentSource.Headless(None), doc => IO.lift(() => body(doc)).OnUiThread()));

    // --- [CHECKS]

    public static Unit CheckFaults(string phase) {
        toSeq(OnUiThread(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true))).Iter(Console.Error.WriteLine);
        RhinoFaults.Current.Check(phase);
        return unit;
    }

    internal static async ValueTask CheckFaultsAsync(string phase) {
        toSeq(await IO.lift(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true)).OnUiThread().RunAsync(CancellationToken.None).ConfigureAwait(false))
            .Iter(Console.Error.WriteLine);
        RhinoFaults.Current.Check(phase);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class RhinoBenchProcess {

    // --- [LIFETIME]

    private const string HostKind = "benchmark";

    private static readonly ManualResetEventSlim s_requested = new();
    private static readonly RhinoStartup s_booted = new();
    private static readonly TaskCompletionSource s_shutdownRequested = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static readonly TaskCompletionSource s_stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);

    public static RhinoMode Mode => RhinoPlatform.Mode;

    [STAThread]
    private static int Main(string[] args) {
        string launchDirectory = Environment.CurrentDirectory;
        IDisposable? lease = null;
        bool nativeStartupAttempted = false;
        try {
            int status;
            using (RhinoPlatform.Prepare(RhinoPlatform.Option("RhinoApplication"), "rasm-rhino-bench-", HostKind)) {
                using JoinableTaskContext mainThread = new();
                JoinableTask<int> benchmarks = mainThread.Factory.RunAsync(() => Task.Run(() => RunBenchmarksAsync(args, launchDirectory), CancellationToken.None));
                using WaitHandle completed = ((IAsyncResult)benchmarks.Task).AsyncWaitHandle;
                if (WaitHandle.WaitAny([s_requested.WaitHandle, completed]) is 0)
                    nativeStartupAttempted = RunOnMainThread(benchmarks.Task, out lease);
                status = benchmarks.Join(CancellationToken.None);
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

    private static async Task<int> RunBenchmarksAsync(string[] args, string launchDirectory) {
        (bool isSuccess, _, CommandLineOptions? options) = BenchmarkEntry.ParseArguments(args);
        IConfig config = RhinoBenchHost.CreateConfig(isSuccess ? options : null, launchDirectory);
        if (!isSuccess || options is { PrintInformation: true } or { ListBenchmarkCaseMode: not ListBenchmarkCaseMode.Disabled })
            return await BenchmarkEntry.RunAsync(typeof(RhinoBenchProcess).Assembly, args, config, CancellationToken.None).ConfigureAwait(false);

        s_requested.Set();
        TimeSpan startup = Debugger.IsAttached ? Timeout.InfiniteTimeSpan : TimeSpan.FromMinutes(2);
        await s_booted.WaitAsync(startup, CancellationToken.None).ConfigureAwait(false);

        FaultCollector failures = new();
        int status;
        try {
            status = await BenchmarkEntry.RunAsync(typeof(RhinoBenchProcess).Assembly, args, config, CancellationToken.None).ConfigureAwait(false);
            await failures.RunAsync(static () => RhinoBenchHost.CheckFaultsAsync("after benchmarks")).ConfigureAwait(false);
        } finally {
            await failures.RunAsync(static () => {
                s_shutdownRequested.SetResult();
                return new ValueTask(s_stopped.Task);
            }).ConfigureAwait(false);
        }
        failures.ThrowIfFaulted();
        return status;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static bool RunOnMainThread(Task<int> benchmarks, out IDisposable? lease) {
        try {
            lease = RhinoPlatform.Reserve(HostKind);
        } catch (Exception error) when (s_booted.Failed(error)) {
            lease = null;
            return false;
        }
        FaultCollector failures = new();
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
                RhinoPlatform.Pump(core, Task.WhenAny(benchmarks, s_shutdownRequested.Task), HostKind);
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

    private sealed class FaultCollector {

        private Seq<Exception> _errors = [];

        internal void Run(Action work) =>
            Try.lift(work).Run().IfFail(error => _errors = _errors.Add(error.ToException()));

        internal async ValueTask RunAsync(Func<ValueTask> work) =>
            (await IO.liftVAsync(_ => work().ToUnit()).RunSafeAsync().ConfigureAwait(false))
                .IfFail(error => _errors = _errors.Add(error.ToException()));

        internal void ThrowIfFaulted() {
            if (_errors.Count is 1)
                ExceptionDispatchInfo.Throw(_errors[0]);
            if (_errors.Count > 1)
                throw new AggregateException(_errors);
        }
    }
}
