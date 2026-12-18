using System.Drawing;
using System.Reflection;
using System.Runtime.CompilerServices;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.VisualStudio.Threading;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.Runtime.InProcess;

namespace Rasm.RhinoCommon.Host;

public enum RhinoMode {
    Headless = 0,
    Interface = 1,
}

internal sealed class RhinoFaults {
    internal static RhinoFaults Current { get; } = new();

    private long _seen;
    private ImmutableArray<Exception> _faults = [];

    internal bool Pending => !_faults.IsEmpty || UnreadLog is not null;

    private FileInfo? UnreadLog => RhinoPlatform.AlertLog is { } alerts && new FileInfo(alerts) is { Exists: true } log && log.Length > Interlocked.Read(ref _seen) ? log : null;

    internal void Reported(string source, Exception exception) => ImmutableInterlocked.Update(ref _faults, static (held, raised) => held.Add(raised), new InvalidOperationException(source, exception));

    internal IO<Unit> Checked(string phase, Action<string> write)
        => IO.lift(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true)).OnMainThread
            .Map(captured => toSeq(captured).Iter(write))
            .Bind(_ => IO.lift(() => Check(phase)));

    internal Unit Check(string phase)
        => (toSeq(ImmutableInterlocked.InterlockedExchange(ref _faults, [])) + Optional(UnreadLog).Map(log => {
            using StreamReader reader = new(log.Open(FileMode.Open, FileAccess.Read, FileShare.ReadWrite));
            reader.BaseStream.Position = Interlocked.Read(ref _seen);
            string records = reader.ReadToEnd();
            _ = Interlocked.Exchange(ref _seen, reader.BaseStream.Position);
            return toSeq(records.Split('\n', StringSplitOptions.RemoveEmptyEntries)).Map(static alert => (Exception)new InvalidOperationException(alert));
        }).IfNone([])) switch {
            { IsEmpty: true } => unit,
            var raised => throw new AggregateException($"Rhino reported faults {phase}", raised),
        };
}

internal sealed class RhinoStartup {
    private readonly TaskCompletionSource<Unit> _completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private enum State { Starting, Permitted, Denied, Waiting, Licensed }

    private readonly Lock _gate = new();
    private State _state;

    internal bool Ready => _completion.Task.IsCompletedSuccessfully;

    internal void Initialized() {
        lock (_gate)
            Transition(_state switch {
                State.Permitted => State.Licensed,
                State.Starting when RhinoApp.CanSave => State.Licensed,
                State.Starting or State.Denied or State.Waiting or State.Licensed => State.Waiting,
            });
    }

    internal void LicenseChanged(object? sender, LicenseStateChangedEventArgs args) {
        lock (_gate)
            Transition((_state, args.CallingRhinoCommonAllowed) switch {
                (State.Waiting or State.Licensed, true) => State.Licensed,
                (State.Waiting or State.Licensed, false) => State.Waiting,
                (_, true) => State.Permitted,
                (_, false) => State.Denied,
            });
    }

    private void Transition(State next) {
        _ = (_state, next) switch {
            (State.Licensed, State.Waiting) => IO.lift(static () => RhinoFaults.Current.Reported(nameof(RhinoApp.LicenseStateChanged),
                new InvalidOperationException("Rhino no longer permits licensed operations."))).Run(),
            (_, State.Licensed) => ignore(_completion.TrySetResult(unit)),
            _ => unit,
        };
        _state = next;
    }

    internal bool Failed(Exception error) => _completion.TrySetException(error);

    internal Task<Unit> LicensedAsync(CancellationToken cancellation) => _completion.Task.WaitAsync(cancellation);
}

internal static partial class RhinoPlatform {
    internal static RhinoMode Mode { get; } = Enum.Parse<RhinoMode>(Option(nameof(RhinoMode)));

    internal static Version SdkBuild { get; } = Version.Parse(Option("RhinoSdkBuild"));

    internal static FilePath PlugInFile => FilePath.From(Option("RhinoPlugIn")).ThrowIfFail();

    internal static string Option(string name)
        => AppContext.GetData(name) as string is { Length: > 0 } value
            ? value
            : throw new InvalidOperationException($"Runtime configuration option '{name}' is required.");

    internal static partial string? AlertLog { get; }

    internal static partial void Prepare(string application);

    internal static partial IDisposable? Reserve(string hostKind);

    internal static partial void RequestWindowedLicense();

    internal static partial void Pump(RhinoCore core, Task work, string hostKind);

    internal static partial void EndHostedProcess(int status);

    internal static partial RhinoDoc? Untitled();

    internal static partial void Close(RhinoDoc doc, string hostKind);
}

internal static partial class RhinoProcess {
    private static readonly ManualResetEventSlim s_requested = new();
    private static readonly RhinoStartup s_booted = new();
    private static readonly TaskCompletionSource s_shutdownRequested = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static readonly TaskCompletionSource s_stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static readonly Atom<HashMap<Assembly, AsyncLazy<Fin<Unit>>>> s_applied = Atom(HashMap<Assembly, AsyncLazy<Fin<Unit>>>());

    internal static bool Booted => s_booted.Ready;

    internal static IO<Unit> Boot
        => IO.liftAsync(static environment => {
            s_requested.Set();
            return s_booted.LicensedAsync(environment.Token);
        });

    internal static IO<T> Finished<T>(IO<T> work, string phase, Action<string> write)
        => (from ran in work.Try().runFin.As()
            from released in Session.Close.OnMainThread.Try().runFin.As()
            from faults in RhinoFaults.Current.Checked(phase, write).Try().runFin.As()
            from stopped in Stopped.Try().runFin.As()
            select (ran, released, faults, stopped).Apply(static (value, _, _, _) => value).As())
        .Bind(static outcome => IO.lift(outcome));

    internal static IO<Unit> Stopped
        => IO.lift(static () => s_shutdownRequested.TrySetResult())
            .Bind(static _ => IO.liftAsync(static environment => s_stopped.Task.WaitAsync(environment.Token).ToUnit()));

    internal static IO<RhinoDoc> Opened(RhinoMode mode)
        => IO.lift(() => Conversions.Required(mode switch {
            RhinoMode.Headless => RhinoDoc.CreateHeadless(file3dmTemplatePath: null),
            RhinoMode.Interface => RhinoPlatform.Untitled(),
        }));

    internal static IO<Unit> Closed(RhinoDoc doc)
        => IO.lift(() => doc.IsHeadless).Bind(headless => headless ? IO.lift(doc.Dispose) : IO.lift(() => {
            doc.Modified = false;
            RhinoPlatform.Close(doc, HostKind);
        }));

    internal static (bool Valid, string Log) Audit(RhinoDoc doc) {
        using TextLog log = new();
        return (doc.Audit(log, attemptRepair: false), log.ToString());
    }

    internal static IO<RhinoView> Floating(RhinoDoc doc, string title, DefinedViewportProjection projection, Size size)
        => (from view in Scopes.Acquired(IO.lift(() => Conversions.Required(doc.Views.Add(title, projection, new Rectangle(System.Drawing.Point.Empty, size), floating: true))),
                static view => Calls.Accepted(view.Close).OnMainThread)
            from sized in (Bound(new HostSkin()) >> IO.lift(() => Viewports.Resize(view, size))).Bracket()
            select view).OnMainThread;

    internal sealed class HostSkin : Skin;

    internal static IO<Unit> Bound(Either<Skin, PlugIn> host)
        => IO.lift(static () => Session.Assembly.IsSucc)
            .Bind(held => when(!held, Scopes.Acquired(Session.Bind(host, typeof(RhinoProcess).Assembly, NullLogger.Instance), static _ => Session.Close)).As());

    internal static IO<Unit> Native => Grasshopper.Bind(static plugIn => Bound(plugIn));

    internal static IO<Unit> Applied(Assembly body, IO<Unit> apply)
        => IO.liftAsync(environment => s_applied.Swap(held => held.TryAdd(body, new AsyncLazy<Fin<Unit>>(() =>
                (Grasshopper.Bind(plugIn => Session.Bind(plugIn, body, NullLogger.Instance)) >> apply.Scoped()).OnMainThread.RunSafeAsync().AsTask())))[body].GetValueAsync(environment.Token))
            .Bind(static applied => IO.lift(applied));

    private static IO<PlugIn> Grasshopper
        => from id in IO.lift(static () => PlugIn.IdFromName("Grasshopper2"))
           from loaded in Calls.Accepted(() => PlugIn.LoadPlugIn(id))
           from plugIn in IO.lift(() => Conversions.Required(PlugIn.Find(id)))
           select plugIn;

    private static partial Task<int> RunAsync(string[] args, string launchDirectory);

    [STAThread]
    private static int Main(string[] args) {
        string launchDirectory = Environment.CurrentDirectory;
        (int Status, bool Hosted) result;
        RhinoPlatform.Prepare(RhinoPlatform.Option("RhinoApplication"));
        using (JoinableTaskContext mainThread = new()) {
            JoinableTask<int> run = mainThread.Factory.RunAsync(() => Task.Run(() => RunAsync(args, launchDirectory), CancellationToken.None));
            using WaitHandle completed = ((IAsyncResult)run.Task).AsyncWaitHandle;
            result = WaitHandle.WaitAny([s_requested.WaitHandle, completed]) is 0 && !run.Task.IsCompleted
                ? Started(run, launchDirectory)
                : (run.Join(CancellationToken.None), false);
        }

        return result.Hosted ? Ended(result.Status) : result.Status;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static (int Status, bool Hosted) Started(JoinableTask<int> run, string launchDirectory)
        => Try.lift(static () => Optional(RhinoPlatform.Reserve(HostKind))).Run().Match(
            Succ: lease => Hosted(run, launchDirectory, lease),
            Fail: error => {
                _ = s_booted.Failed(error.ToException());
                return (run.Join(CancellationToken.None), false);
            });

    private static (int Status, bool Hosted) Hosted(JoinableTask<int> run, string launchDirectory, Option<IDisposable> lease) {
        try {
            _ = (Try.lift(() => Pumped(run.Task)).Run(), Try.lift(static () => RhinoFaults.Current.Check(s_booted.Ready ? "during shutdown" : "during startup")).Run())
                .Apply(static (_, _) => unit).As()
                .Match(
                    Succ: static _ => s_stopped.TrySetResult(),
                    Fail: static error => error.ToException() switch {
                        var fault when s_booted.Failed(fault) => true,
                        var fault when s_shutdownRequested.Task.IsCompleted => s_stopped.TrySetException(fault),
                        var fault => throw new InvalidOperationException($"The Rhino {HostKind} host faulted before its run requested shutdown.", fault),
                    });
            return (run.Join(CancellationToken.None), true);
        } finally {
            try {
                Environment.CurrentDirectory = launchDirectory;
            } finally {
                _ = lease.Iter(static held => held.Dispose());
            }
        }
    }

    private static int Ended(int status) {
        Console.Out.Flush();
        Console.Error.Flush();
        RhinoPlatform.EndHostedProcess(status);
        return status;
    }

    private static Unit Pumped(Task<int> run) {
        HostUtils.OnExceptionReport += RhinoFaults.Current.Reported;
        RhinoApp.LicenseStateChanged += s_booted.LicenseChanged;
        try {
            string[] arguments = OperatingSystem.IsMacOS() ? ["/batchmode", "/nosplash"] : ["/batchmode", "/nosplash", "/notemplate"];
            using RhinoCore core = new(arguments, RhinoPlatform.Mode switch {
                RhinoMode.Headless => WindowStyle.NoWindow,
                RhinoMode.Interface => WindowStyle.Hidden,
            });
            RhinoApp.CommandWindowCaptureEnabled = true;
            _ = (Build: RhinoApp.Version, Unattended: RhinoApp.IsRunningHeadless == (RhinoPlatform.Mode is RhinoMode.Headless) && RhinoApp.IsOnMainThread
            && RhinoApp.IsRunningUnattended) switch {
                (Version build, _) when build.Major != RhinoPlatform.SdkBuild.Major || build < RhinoPlatform.SdkBuild =>
                    throw new InvalidOperationException($"Rhino {build} must match the major version of RhinoCommon {RhinoPlatform.SdkBuild} and meet its minimum build."),
                (_, false) => throw new InvalidOperationException($"Rhino did not start in unattended {RhinoPlatform.Mode} mode on the main thread."),
                _ => unit,
            };
            _ = when(!RhinoApp.CanSave && RhinoPlatform.Mode is RhinoMode.Interface, IO.lift(RhinoPlatform.RequestWindowedLicense)).As().Run();
            _ = RhinoFaults.Current.Check("during startup");
            s_booted.Initialized();
            RhinoPlatform.Pump(core, Task.WhenAny(run, s_shutdownRequested.Task), HostKind);
            return unit;
        } finally {
            RhinoApp.LicenseStateChanged -= s_booted.LicenseChanged;
            HostUtils.OnExceptionReport -= RhinoFaults.Current.Reported;
        }
    }
}
