using System.Diagnostics;
using System.Drawing;
using System.Runtime.CompilerServices;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents.Host;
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

    private readonly string? _alerts = RhinoPlatform.AlertLog;
    private long _seen;
    private ImmutableArray<Exception> _faults = [];

    internal bool Pending => !_faults.IsEmpty || UnreadLog is not null;

    private FileInfo? UnreadLog => _alerts is { } alerts && new FileInfo(alerts) is { Exists: true } log && log.Length > Interlocked.Read(ref _seen) ? log : null;

    internal void Reported(string source, Exception exception)
        => ImmutableInterlocked.Update(ref _faults, static (held, raised) => held.Add(raised), new InvalidOperationException(source, exception));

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

    internal Task<Unit> LicensedAsync(CancellationToken cancellation)
        => RhinoProcess.WaitForAsync(_completion, "Rhino initialization and license", TimeSpan.FromMinutes(2), cancellation);
}

internal static partial class RhinoPlatform {
    internal static RhinoMode Mode { get; } = Enum.Parse<RhinoMode>(Option(nameof(RhinoMode)));

    internal static Version SdkBuild { get; } = Version.Parse(Option("RhinoSdkBuild"));

    internal static string Option(string name)
        => AppContext.GetData(name) as string is { Length: > 0 } value
            ? value
            : throw new InvalidOperationException($"Runtime configuration option '{name}' is required.");

    internal static partial string? AlertLog { get; }

    internal static partial IDisposable? Prepare(string application, string hostKind);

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

    internal static bool Booted => s_booted.Ready;

    internal static async Task WaitForAsync(Task completion, string expected, TimeSpan timeout, CancellationToken cancellation) {
        try {
            await completion.WaitAsync(Debugger.IsAttached ? Timeout.InfiniteTimeSpan : timeout, TimeProvider.System, cancellation).ConfigureAwait(false);
        } catch (TimeoutException error) when (!completion.IsFaulted) {
            throw new TimeoutException($"Timed out waiting for {expected} after {timeout}.", error);
        }
    }

    internal static Task<T> WaitForAsync<T>(TaskCompletionSource<T> signal, string expected, TimeSpan timeout, CancellationToken cancellation)
        => WaitForAsync<T>(signal.Task.WaitAsync, expected, timeout, cancellation);

    internal static Task<T> WaitForAsync<T>(Task<T> completion, string expected, TimeSpan timeout, CancellationToken cancellation)
        => WaitForAsync<T>(completion.WaitAsync, expected, timeout, cancellation);

    private static async Task<T> WaitForAsync<T>(Func<TimeSpan, TimeProvider, CancellationToken, Task<T>> wait, string expected, TimeSpan timeout, CancellationToken cancellation) {
        try {
            return await wait(Debugger.IsAttached ? Timeout.InfiniteTimeSpan : timeout, TimeProvider.System, cancellation).ConfigureAwait(false);
        } catch (TimeoutException error) {
            throw new TimeoutException($"Timed out waiting for {expected} after {timeout}.", error);
        }
    }

    internal static IO<Unit> Boot
        => IO.liftAsync(static environment => {
            s_requested.Set();
            return s_booted.LicensedAsync(environment.Token);
        });

    internal static IO<T> Finished<T>(IO<T> work, string phase, Action<string> write)
        => (from ran in work.Try().runFin.As()
            from faults in RhinoFaults.Current.Checked(phase, write).Try().runFin.As()
            from stopped in IO.liftVAsync(static environment => {
                _ = s_shutdownRequested.TrySetResult();
                return new ValueTask(WaitForAsync(s_stopped.Task, "RhinoCore shutdown", TimeSpan.FromMinutes(2), environment.Token)).ToUnit();
            }).Try().runFin.As()
            select (ran, faults, stopped).Apply(static (value, _, _) => value).As())
        .Bind(static outcome => IO.lift(outcome));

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

    internal static RhinoView Floating(RhinoDoc doc, string title, DefinedViewportProjection projection, Size size) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(size.Width, nameof(size));
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(size.Height, nameof(size));
        return Conversions.Required(doc.Views.Add(title, projection, new Rectangle(System.Drawing.Point.Empty, size), floating: true)).ThrowIfFail();
    }

    internal static IO<Unit> Bound(Either<Skin, PlugIn> host) => use(Session.Bind(host, typeof(RhinoProcess).Assembly, NullLogger.Instance), static _ => Session.Close);

    internal static IO<Unit> Native
        => from id in IO.lift(static () => PlugIn.IdFromName("Grasshopper2"))
           from loaded in Calls.Accepted(() => PlugIn.LoadPlugIn(id))
           from plugIn in IO.lift(() => Conversions.Required(PlugIn.Find(id)))
           from bound in Bound(plugIn)
           select bound;

    private static partial Task<int> RunAsync(string[] args, string launchDirectory);

    [STAThread]
    private static int Main(string[] args) {
        string launchDirectory = Environment.CurrentDirectory;
        Func<int, int> ended;
        int status;
        using (RhinoPlatform.Prepare(RhinoPlatform.Option("RhinoApplication"), HostKind)) {
            try {
                using JoinableTaskContext mainThread = new();
                JoinableTask<int> run = mainThread.Factory.RunAsync(() => Task.Run(() => RunAsync(args, launchDirectory), CancellationToken.None));
                using WaitHandle completed = ((IAsyncResult)run.Task).AsyncWaitHandle;
                ended = WaitHandle.WaitAny([s_requested.WaitHandle, completed]) is 0 && !run.Task.IsCompleted ? Started(run.Task) : static code => code;
                status = run.Join(CancellationToken.None);
            } finally {
                Environment.CurrentDirectory = launchDirectory;
            }
        }

        return ended(status);
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static Func<int, int> Started(Task<int> run)
        => Try.lift(static () => Optional(RhinoPlatform.Reserve(HostKind))).Run().Match(
            Succ: lease => Hosted(run, lease),
            Fail: static error => {
                _ = s_booted.Failed(error.ToException());
                return static status => status;
            });

    private static Func<int, int> Hosted(Task<int> run, Option<IDisposable> lease) {
        _ = (Try.lift(() => Pumped(run)).Run(), Try.lift(static () => RhinoFaults.Current.Check(s_booted.Ready ? "during shutdown" : "during startup")).Run())
            .Apply(static (_, _) => unit).As()
            .Match(
                Succ: static _ => s_stopped.TrySetResult(),
                Fail: static error => error.ToException() switch {
                    var fault when s_booted.Failed(fault) => true,
                    var fault when s_shutdownRequested.Task.IsCompleted => s_stopped.TrySetException(fault),
                    var fault => throw new InvalidOperationException($"The Rhino {HostKind} host faulted before its run requested shutdown.", fault),
                });
        return status => {
            Console.Out.Flush();
            Console.Error.Flush();
            RhinoPlatform.EndHostedProcess(status);
            _ = lease.Iter(static held => held.Dispose());
            return status;
        };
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
