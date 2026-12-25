using System.Collections.Concurrent;
using System.Drawing;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.VisualStudio.Threading;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.Runtime.InProcess;

namespace Rasm.RhinoCommon.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RhinoMode {
    Headless = 0,
    Interface = 1,
}

internal sealed class RhinoFaults(Func<Option<string>> alertLog) {
    internal static RhinoFaults Current { get; } = new(static () => RhinoPlatform.AlertLog);

    private readonly Lock _reader = new();
    private long _seen;
    private ImmutableArray<Exception> _faults = [];

    internal bool Pending {
        get {
            lock (_reader)
                return !_faults.IsEmpty || UnreadLog.IsSome;
        }
    }

    private Option<FileInfo> UnreadLog => alertLog().Map(static path => new FileInfo(path)).Filter(log => log.Exists && log.Length > _seen);

    internal void Reported(string source, Exception exception) => ImmutableInterlocked.Update(ref _faults, static (held, raised) => held.Add(raised), new InvalidOperationException(source, exception));

    internal IO<Unit> Checked(string phase, Action<string> write)
        => IO.lift(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true)).OnMainThread
            .Bind(captured => IO.lift(() => toSeq(captured).Iter(write)))
            .Ensuring(IO.lift(() => Check(phase)));

    internal Unit Check(string phase, bool final = false)
        => Drained(final) switch {
            { IsEmpty: true } => unit,
            var raised => throw new InvalidOperationException($"Rhino reported faults {phase}.", new AggregateException(raised)),
        };

    private Seq<Exception> Drained(bool final) {
        lock (_reader) {
            Seq<Exception> alerts = Try.lift(() => UnreadLog.Match(Some: log => ReadAlerts(log, final), None: static () => Seq<Exception>())).Run()
                .IfFail(static error => Seq<Exception>(new IOException("Could not read Rhino's alert log.", error.ToException())));
            return toSeq(ImmutableInterlocked.InterlockedExchange(ref _faults, [])) + alerts;
        }
    }

    private Seq<Exception> ReadAlerts(FileInfo log, bool final) {
        using FileStream stream = log.Open(FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
        byte[] records = GC.AllocateUninitializedArray<byte>(checked((int)(stream.Length - _seen)));
        stream.Position = _seen;
        stream.ReadExactly(records);
        int end = records.AsSpan().LastIndexOf((byte)'\n') + 1;
        _seen += final ? records.Length : end;
        Seq<Exception> complete = toSeq(Encoding.UTF8.GetString(records, 0, end).Split('\n', StringSplitOptions.RemoveEmptyEntries))
            .Map(static alert => (Exception)new InvalidOperationException(alert));
        return final && end < records.Length
            ? complete.Add(new InvalidDataException($"Rhino's final alert record was incomplete. {Encoding.UTF8.GetString(records.AsSpan(end))}"))
            : complete;
    }
}

internal sealed class RhinoStartup(Action revoked) {
    private enum State { Starting, Permitted, Denied, Waiting, Licensed, Ended }

    private readonly TaskCompletionSource<Unit> _completion = new(TaskCreationOptions.RunContinuationsAsynchronously);

    private readonly Lock _gate = new();
    private State _state;

    internal bool Ready => _completion.Task.IsCompletedSuccessfully;

    internal void Initialized(bool canSave)
        => Transition(state => (state, canSave) switch {
            (State.Permitted, _) or (State.Starting, true) => State.Licensed,
            (State.Starting or State.Denied, _) => State.Waiting,
            _ => state,
        });

    internal void LicenseChanged(object? sender, LicenseStateChangedEventArgs args)
        => Transition(state => (state, args.CallingRhinoCommonAllowed) switch {
            (State.Ended, _) => State.Ended,
            (State.Waiting or State.Licensed, true) => State.Licensed,
            (State.Waiting or State.Licensed, false) => State.Waiting,
            (_, true) => State.Permitted,
            (_, false) => State.Denied,
        });

    private void Transition(Func<State, State> next) {
        lock (_gate) {
            State previous = _state;
            _state = next(previous);
            _ = (previous, _state) switch {
                (_, State.Licensed) => ignore(_completion.TrySetResult(unit)),
                (State.Licensed, _) => fun(revoked)(),
                _ => unit,
            };
        }
    }

    internal Fin<Unit> Ended(Fin<Unit> outcome) {
        lock (_gate) {
            _state = State.Ended;
            Option<Error> failure = _completion.Task.IsCompleted ? None : Some(outcome.Match(
                Succ: static _ => Error.New(new InvalidOperationException("Rhino stopped before licensed operations became available.")),
                Fail: identity));
            return failure.Match(Some: error => {
                _completion.SetException(error.ToException());
                return error;
            }, None: () => outcome);
        }
    }

    internal Task<Unit> LicensedAsync(CancellationToken cancellation) => _completion.Task.WaitAsync(cancellation);
}

internal sealed record HostProfile(string[] Arguments, IO<Unit> Activate, IO<Unit> Restore);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoPlatform {
    internal static RhinoMode Mode { get; } = Enum.Parse<RhinoMode>(Option(nameof(RhinoMode)));

    internal static Version SdkBuild { get; } = Version.Parse(Option("RhinoSdkBuild"));

    internal static FilePath PlugInFile => FilePath.From(Option("RhinoPlugIn")).ThrowIfFail();

    internal static string Option(string name)
        => AppContext.GetData(name) as string is { Length: > 0 } value
            ? value
            : throw new InvalidOperationException($"Runtime configuration option '{name}' is required.");

    internal static partial Option<string> AlertLog { get; }

    internal static partial Action? Prepare(string application);

    internal static partial HostProfile Profile(DirectoryInfo home, string hostKind);

    internal static partial void RequestWindowedLicense();

    internal static partial void Pump(RhinoCore core, Task work, string hostKind);

    internal static partial void EndHostedProcess(int status);

    internal static partial RhinoDoc? Untitled();

    internal static partial void Close(uint serial, string hostKind);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal static partial class RhinoProcess {
    private static readonly AsyncManualResetEvent s_requested = new();
    private static readonly RhinoStartup s_booted = new(static () => RhinoFaults.Current.Reported(nameof(RhinoApp.LicenseStateChanged),
        new InvalidOperationException("Rhino no longer permits licensed operations.")));
    private static readonly TaskCompletionSource s_shutdownRequested = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static readonly TaskCompletionSource<Fin<Unit>> s_stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static readonly ConcurrentDictionary<Assembly, AsyncLazy<Fin<Unit>>> s_applied = new();

    internal static bool Booted => s_booted.Ready;

    internal static IO<Unit> Boot
        => IO.liftAsync(static environment => {
            s_requested.Set();
            return s_booted.LicensedAsync(environment.Token);
        });

    internal static IO<T> Finished<T>(IO<T> work, string phase, Action<string> write)
        => work.Ensuring(Calls.Each(Seq(Session.Close.OnMainThread, RhinoFaults.Current.Checked(phase, write), Stopped)));

    internal static IO<Unit> StopRequested => IO.lift(static () => ignore(s_shutdownRequested.TrySetResult())).Uninterrupted;

    internal static IO<Unit> Stopped
        => StopRequested >> IO.liftAsync(static environment => s_stopped.Task.WaitAsync(environment.Token)).Bind(static outcome => IO.lift(outcome));

    internal static IO<RhinoDoc> Opened(RhinoMode mode)
        => IO.lift(() => Conversions.Required(mode switch {
            RhinoMode.Headless => RhinoDoc.CreateHeadless(file3dmTemplatePath: null),
            RhinoMode.Interface => RhinoPlatform.Untitled(),
        }));

    internal static IO<Unit> Closed(RhinoDoc doc)
        => IO.lift(() => doc.IsHeadless).Bind(headless => headless ? IO.lift(doc.Dispose) : IO.lift(() => RhinoPlatform.Close(doc.RuntimeSerialNumber, HostKind)));

    internal static (bool Valid, string Log) Audit(RhinoDoc doc) {
        using TextLog log = new();
        return (doc.Audit(log, attemptRepair: false), log.ToString());
    }

    internal static IO<RhinoView> Floating(RhinoDoc doc, string title, DefinedViewportProjection projection, Size size)
        => (from view in Scopes.Acquired(IO.lift(() => Conversions.Required(doc.Views.Add(title, projection, new Rectangle(System.Drawing.Point.Empty, size), floating: true))),
                static view => Calls.Accepted(view.Close).OnMainThread)
            from sized in (Bound() >> MainLoop.Turn >> IO.lift(() => Viewports.Resize(view, size))).Bracket()
            select view).OnMainThread;

    private sealed class HostSkin : Skin;

    internal static IO<Unit> Bound(PlugIn? plugIn = null)
        => IO.lift(static () => Session.Assembly.IsSucc)
            .Bind(held => held ? unitIO : Scopes.Acquired((plugIn switch {
                null when OperatingSystem.IsLinux() => IO.lift(static () => Conversions.Identified(typeof(RhinoProcess).Assembly))
                    .Bind(static product => Session.Open(product, typeof(RhinoProcess).Assembly, NullLogger.Instance)),
                null => Session.Open(new HostSkin(), typeof(RhinoProcess).Assembly, NullLogger.Instance),
                _ => Session.Open(plugIn, typeof(RhinoProcess).Assembly, NullLogger.Instance),
            }).Map(unit), static _ => Session.Close));

    internal static IO<Unit> Native => Grasshopper.Bind(Bound);

    internal static IO<Unit> Applied(Assembly body, IO<Unit> apply)
        => IO.liftAsync(environment => s_applied.GetOrAdd(body, static (assembly, register) => new AsyncLazy<Fin<Unit>>(() =>
                (Grasshopper.Bind(plugIn => Session.Bind(plugIn, assembly, NullLogger.Instance)) >> register.Scoped()).OnMainThread.RunSafeAsync().AsTask()),
            apply).GetValueAsync(environment.Token))
            .Bind(static applied => IO.lift(applied));

    private static IO<PlugIn> Grasshopper
        => IO.lift(static () => PlugIn.IdFromName("Grasshopper2"))
            .Bind(static id => Calls.Accepted(() => PlugIn.LoadPlugIn(id)) >> IO.lift(() => Conversions.Required(PlugIn.Find(id))));

    private static partial Task<int> RunAsync(string[] args, string launchDirectory);

    [STAThread]
    private static int Main(string[] args) {
        string launchDirectory = Environment.CurrentDirectory;
        Action? release = RhinoPlatform.Prepare(RhinoPlatform.Option("RhinoApplication"));
        try {
            using JoinableTaskContext mainThread = new();
            JoinableTask<int> run = mainThread.Factory.RunAsync(() => Task.Run(() => RunAsync(args, launchDirectory), CancellationToken.None));
            _ = mainThread.Factory.Run(() => Task.WhenAny(s_requested.WaitAsync(CancellationToken.None), run.JoinAsync(CancellationToken.None)));
            return run.Task.IsCompleted ? run.Join(CancellationToken.None) : RunHosted(run, launchDirectory);
        } finally {
            release?.Invoke();
        }
    }

    private static int RunHosted(JoinableTask<int> run, string launchDirectory) {
        Fin<HostProfile> profile = Profiled(launchDirectory);
        Fin<Unit> outcome = s_booted.Ended(profile.Bind(active => Try.lift(() => Hosted(run.Task, active.Arguments)).Run()));
        bool stranded = outcome.IsFail && Booted && !s_shutdownRequested.Task.IsCompleted && !run.Task.IsCompleted;
        Fin<Unit> native = stranded ? outcome.MapFail(static error => Error.New(new InvalidOperationException(
            $"The Rhino {HostKind} host faulted before its run requested shutdown.", error.ToException()))) : outcome;
        _ = s_stopped.TrySetResult(native);

        Fin<int> runner = stranded ? 1 : Try.lift(() => run.Join(CancellationToken.None)).Run();
        Fin<Unit> disposed = profile.Match(Succ: static active => active.Restore.RunSafe(), Fail: static _ => unit);
        int status = (runner, native, disposed).Apply(static (code, _, _) => code).As().IfFail(error => {
            Console.Error.WriteLine(error.ToException());
            return runner.IfFail(1) switch { 0 => 1, var code => code };
        });
        return profile.IsSucc ? Ended(status) : status;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static Fin<HostProfile> Profiled(string launchDirectory)
        => IO.lift(static () => new TemporaryFolder(nameof(HostProfile) + "-")).Transferring(home => {
            HostProfile profile = RhinoPlatform.Profile(home.Root, HostKind);
            IO<Unit> restore = IO.lift(() => { Environment.CurrentDirectory = launchDirectory; }).Ensuring(profile.Restore);
            return (IO.lift(() => { Environment.CurrentDirectory = home.FullName; }) >> profile.Activate)
                .Ensuring(result => when(result.IsFail, restore))
                .Map(_ => profile with { Restore = restore.Ensuring(IO.lift(home.Dispose)) });
        }, static home => IO.lift(home.Dispose)).RunSafe();

    private static Fin<Unit> Hosted(Task<int> run, string[] arguments) {
        Fin<Unit> pumped;
        Fin<Unit> disposed;
        HostUtils.OnExceptionReport += RhinoFaults.Current.Reported;
        try {
            RhinoApp.LicenseStateChanged += s_booted.LicenseChanged;
            Fin<RhinoCore> opened = Try.lift(() => new RhinoCore(["/batchmode", "/nosplash", .. arguments], RhinoPlatform.Mode switch {
                RhinoMode.Headless => WindowStyle.NoWindow,
                RhinoMode.Interface => WindowStyle.Hidden,
            })).Run();
            pumped = opened.Bind(core => Try.lift(() => Pumped(core, run)).Run());
            disposed = IO.lift(static () => { RhinoApp.LicenseStateChanged -= s_booted.LicenseChanged; })
                .Ensuring(opened.Match(Succ: static core => IO.lift(core.Dispose), Fail: static _ => unitIO)).RunSafe();
        } finally {
            HostUtils.OnExceptionReport -= RhinoFaults.Current.Reported;
        }

        Fin<Unit> faults = Try.lift(static () => RhinoFaults.Current.Check(Booted ? "during shutdown" : "during startup", final: true)).Run();
        return (pumped, disposed, faults).Apply(static (_, _, _) => unit).As();
    }

    private static int Ended(int status) {
        Console.Out.Flush();
        Console.Error.Flush();
        RhinoPlatform.EndHostedProcess(status);
        return status;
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
        _ = RhinoFaults.Current.Check("during startup");
        s_booted.Initialized(RhinoApp.CanSave);
        RhinoPlatform.Pump(core, Task.WhenAny(run, s_shutdownRequested.Task), HostKind);
        return unit;
    }
}
