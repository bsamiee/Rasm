using System.Collections.Concurrent;
using System.Drawing;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.Runtime.InProcess;

namespace Rasm.RhinoCommon.Host;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum RhinoMode {
    Headless = 0,
    Interface = 1,
}

internal sealed class RhinoFaults {
    private readonly Lock _gate = new();
    private Seq<Exception> _reported = [];
    private int _read;
    private Option<string> _alertLog;

    internal bool Pending {
        get {
            lock (_gate)
                return !_reported.IsEmpty || Unread().Length > 0;
        }
    }

    internal void Watch(string path) {
        lock (_gate)
            _alertLog = path;
    }

    internal void Reported(string source, Exception exception) {
        lock (_gate)
            _reported = _reported.Add(new InvalidOperationException(source, exception));
    }

    internal IO<Unit> Checked(string phase, Action<string> write)
        => IO.lift(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true)).OnMainThread
            .Bind(captured => IO.lift(() => toSeq(captured).Iter(write)))
            .Ensuring(IO.lift(() => Check(phase)));

    internal Unit Check(string phase) {
        lock (_gate) {
            string[] alerts = Unread();
            Seq<Exception> raised = _reported + toSeq(alerts).Map(static Exception (alert) => new InvalidOperationException(alert));
            (_reported, _read) = ([], _read + alerts.Length);
            return raised.IsEmpty ? unit : throw new InvalidOperationException($"Rhino reported faults {phase}.", new AggregateException(raised));
        }
    }

    private string[] Unread() => _alertLog.Filter(File.Exists).Match(Some: log => File.ReadAllLines(log)[_read..], None: static () => []);
}

internal sealed class RhinoStartup(Action revoked) {
    private readonly TaskCompletionSource<Unit> _licensed = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Lock _gate = new();
    private (bool Running, bool? Allowed) _state;

    internal bool Ready => _licensed.Task.IsCompletedSuccessfully;

    internal Task<Unit> LicensedAsync(CancellationToken cancellation) => _licensed.Task.WaitAsync(cancellation);
    internal void Initialized(bool canSave) => Transition(state => (true, state.Allowed ?? canSave));
    internal void LicenseChanged(object? sender, LicenseStateChangedEventArgs args) => Transition(state => (state.Running, args.CallingRhinoCommonAllowed));

    internal Fin<Unit> Ended(Fin<Unit> outcome) {
        Error failure = outcome.Match(
            Succ: static _ => Error.New(new InvalidOperationException("Rhino stopped before licensed operations became available.")),
            Fail: static error => error.ToException() switch {
                COMException { HResult: unchecked((int)0x80004005) } cause when OperatingSystem.IsWindows() =>
                    Error.New(new InvalidOperationException(
                        "RhinoCore failed during Windows startup. One cause of this HRESULT is “Rhino could not get a license without asking for one, and batch mode does not ask.” Start Rhino interactively in Windows to see the license status.",
                        cause)),
                _ => error,
            });
        return _licensed.TrySetException(failure.ToException()) ? failure : outcome;
    }

    private void Transition(Func<(bool Running, bool? Allowed), (bool Running, bool? Allowed)> next) {
        lock (_gate) {
            bool licensed = _state is (true, true);
            _state = next(_state);
            _ = (licensed, _state is (true, true)) switch {
                (false, true) => ignore(_licensed.TrySetResult(unit)),
                (true, false) => fun(revoked)(),
                _ => unit,
            };
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoPlatform {
    internal static RhinoMode Mode { get; } = Enum.Parse<RhinoMode>(Option(nameof(RhinoMode)));
    internal static Version SdkBuild { get; } = Version.Parse(Option("RhinoSdkBuild"));

    internal static FilePath PlugInFile => FilePath.From(Option("RhinoPlugIn")).ThrowIfFail();

    internal static string Option(string name)
        => AppContext.GetData(name) as string is { Length: > 0 } value
            ? value
            : throw new InvalidOperationException($"Runtime configuration option '{name}' is required.");

    internal static void ResolveVia(Func<AssemblyName, string?> path)
        => AssemblyLoadContext.Default.Resolving += (context, name) => path(name) is { } found ? context.LoadFromAssemblyPath(found) : null;

    internal static partial void Prepare(string application);
    internal static partial string[] Enter(DirectoryInfo home);
    internal static partial void RequestWindowedLicense();
    internal static partial void Pump(RhinoCore core, Task work);
    internal static partial void EndHostedProcess(int status);
    internal static partial RhinoDoc? Untitled();
    internal static partial void Close(uint serial);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static partial class RhinoProcess {
    private sealed class HostSkin : Skin;

    internal static RhinoFaults Faults { get; } = new();

    private static readonly RhinoStartup s_booted = new(static () => Faults.Reported(nameof(RhinoApp.LicenseStateChanged),
        new InvalidOperationException("Rhino no longer permits licensed operations.")));

    private static readonly AsyncManualResetEvent s_requested = new();
    private static readonly TaskCompletionSource s_shutdownRequested = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static readonly TaskCompletionSource<Fin<Unit>> s_stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static readonly ConcurrentDictionary<Assembly, AsyncLazy<Fin<Unit>>> s_applied = new();

    private static bool Booted => s_booted.Ready;
    internal static IO<Unit> StopRequested => IO.lift(static () => ignore(s_shutdownRequested.TrySetResult())).Uninterrupted;
    internal static IO<Unit> Native => Grasshopper.Bind(Bound);

    private static IO<Unit> Stopped
        => StopRequested >> IO.liftAsync(static environment => s_stopped.Task.WaitAsync(environment.Token)).Bind(static outcome => IO.lift(outcome));

    private static IO<PlugIn> Grasshopper
        => IO.lift(static () => PlugIn.IdFromName("Grasshopper2"))
            .Bind(static id => Calls.Accepted(() => PlugIn.LoadPlugIn(id)) >> IO.lift(() => Conversions.Required(PlugIn.Find(id))));

    internal static Task<Unit> BootAsync(CancellationToken cancellation) {
        s_requested.Set();
        return s_booted.LicensedAsync(cancellation);
    }

    internal static IO<Unit> Finished(string phase, Action<string> write)
        => IO.lift(static () => Booted)
            .Bind(booted => when(booted, Seq(Session.Close.OnMainThread, Faults.Checked(phase, write), Stopped).RunEvery()).As());

    internal static IO<RhinoDoc> Opened(RhinoMode mode)
        => IO.lift(() => Conversions.Required(mode switch {
            RhinoMode.Headless => RhinoDoc.CreateHeadless(file3dmTemplatePath: null),
            RhinoMode.Interface => RhinoPlatform.Untitled(),
        }));

    internal static IO<Unit> Closed(RhinoDoc doc)
        => IO.lift(() => doc.IsHeadless).Bind(headless => headless ? IO.lift(doc.Dispose) : IO.lift(() => RhinoPlatform.Close(doc.RuntimeSerialNumber)));

    internal static (bool Valid, string Log) Audit(RhinoDoc doc) {
        using TextLog log = new();
        return (doc.Audit(log, attemptRepair: false), log.ToString());
    }

    internal static IO<RhinoView> Floating(RhinoDoc doc, string title, DefinedViewportProjection projection, Size size)
        => (from view in Scopes.Acquired(IO.lift(() => Conversions.Required(doc.Views.Add(title, projection, new Rectangle(System.Drawing.Point.Empty, size), floating: true))),
                static view => Calls.Accepted(view.Close).OnMainThread)
            from sized in (Bound() >> MainLoop.Turn >> IO.lift(() => Viewports.Resize(view, size))).Bracket()
            select view).OnMainThread;

    internal static IO<Unit> Bound(PlugIn? plugIn = null)
        => IO.lift(static () => Session.Assembly.IsSucc)
            .Bind(held => held ? unitIO : Scopes.Acquired((plugIn switch {
                null when OperatingSystem.IsLinux() => IO.lift(static () => Conversions.Identified(typeof(RhinoProcess).Assembly))
                    .Bind(static product => Session.Open(product, typeof(RhinoProcess).Assembly, NullLogger.Instance)),
                null => Session.Open(new HostSkin(), typeof(RhinoProcess).Assembly, NullLogger.Instance),
                _ => Session.Open(plugIn, typeof(RhinoProcess).Assembly, NullLogger.Instance),
            }).Map(unit), static _ => Session.Close));

    internal static IO<Unit> Applied(Assembly body, IO<Unit> apply)
        => IO.liftAsync(environment => s_applied.GetOrAdd(body, static (assembly, register) => new AsyncLazy<Fin<Unit>>(() =>
                Grasshopper.Bind(plugIn => Session.Open(plugIn, assembly, NullLogger.Instance)).Bind(_ => register.Scoped()).OnMainThread.RunSafeAsync().AsTask()),
            apply).GetValueAsync(environment.Token))
            .Bind(static applied => IO.lift(applied));

    private static partial Task<int> RunAsync(string[] args);

    [STAThread]
    private static int Main(string[] args) {
        RhinoPlatform.Prepare(RhinoPlatform.Option("RhinoApplication"));
        using JoinableTaskContext mainThread = new();
        JoinableTask<int> run = mainThread.Factory.RunAsync(() => Task.Run(() => RunAsync(args), CancellationToken.None));
        _ = mainThread.Factory.Run(() => Task.WhenAny(s_requested.WaitAsync(CancellationToken.None), run.JoinAsync(CancellationToken.None)));
        return run.Task.IsCompleted ? run.Join(CancellationToken.None) : RunHosted(run);
    }

    private static int RunHosted(JoinableTask<int> run) {
        DirectoryInfo home = Directory.CreateTempSubdirectory("rhino-");
        Fin<Unit> native = s_booted.Ended(Try.lift(() => {
            Environment.CurrentDirectory = home.FullName;
            return Hosted(run.Task, RhinoPlatform.Enter(home));
        }).Run());
        bool stranded = native.IsFail && Booted && !s_shutdownRequested.Task.IsCompleted && !run.Task.IsCompleted;
        _ = s_stopped.TrySetResult(native);

        Fin<int> runner = stranded ? 1 : Try.lift(() => run.Join(CancellationToken.None)).Run();
        Fin<Unit> removed = Try.lift(() => {
            Environment.CurrentDirectory = AppContext.BaseDirectory;
            home.Delete(recursive: true);
        }).Run();
        int status = (runner, native, removed).Apply(static (code, _, _) => code).As().IfFail(error => {
            Console.Error.WriteLine(error.ToException());
            return runner.IfFail(1) switch { 0 => 1, var code => code };
        });
        Console.Out.Flush();
        Console.Error.Flush();
        RhinoPlatform.EndHostedProcess(status);
        return status;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static Fin<Unit> Hosted(Task<int> run, string[] arguments) {
        IO<Unit> pump = use(() => new RhinoCore(["/batchmode", "/nosplash", .. arguments], RhinoPlatform.Mode switch {
            RhinoMode.Headless => WindowStyle.NoWindow,
            RhinoMode.Interface => WindowStyle.Hidden,
        })).Map(core => Pumped(core, run));
        IO<Unit> licensed = (IO.lift(static () => RhinoApp.LicenseStateChanged += s_booted.LicenseChanged) >> pump)
            .Ensuring(IO.lift(static () => RhinoApp.LicenseStateChanged -= s_booted.LicenseChanged)).Bracket();
        return (IO.lift(static () => HostUtils.OnExceptionReport += Faults.Reported) >> licensed)
            .Ensuring(IO.lift(static () => HostUtils.OnExceptionReport -= Faults.Reported))
            .Ensuring(IO.lift(static () => Faults.Check(Booted ? "during shutdown" : "during startup"))).RunSafe();
    }

    private static Unit Pumped(RhinoCore core, Task<int> run) {
        RhinoApp.CommandWindowCaptureEnabled = true;
        _ = (Build: RhinoApp.Version, Unattended: RhinoApp.IsRunningHeadless == (RhinoPlatform.Mode is RhinoMode.Headless) && RhinoApp.IsOnMainThread
        && RhinoApp.IsRunningUnattended) switch {
            (Version build, _) when build.Major != RhinoPlatform.SdkBuild.Major || (build.Minor, build.Build).CompareTo((RhinoPlatform.SdkBuild.Minor, RhinoPlatform.SdkBuild.Build)) < 0 =>
                throw new InvalidOperationException($"Rhino {build} must match the major version of RhinoCommon {RhinoPlatform.SdkBuild} and meet its minimum build."),
            (_, false) => throw new InvalidOperationException($"Rhino did not start in unattended {RhinoPlatform.Mode} mode on the main thread."),
            _ => unit,
        };
        _ = when(!RhinoApp.CanSave && RhinoPlatform.Mode is RhinoMode.Interface, IO.lift(RhinoPlatform.RequestWindowedLicense)).As().Run();
        _ = Faults.Check("during startup");
        s_booted.Initialized(RhinoApp.CanSave);
        RhinoPlatform.Pump(core, Task.WhenAny(run, s_shutdownRequested.Task));
        return unit;
    }
}
