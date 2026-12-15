using System.Diagnostics;
using System.Runtime.CompilerServices;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.Runtime.InProcess;

namespace Rasm.RhinoCommon.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RhinoMode {
    Headless = 0,
    Interface = 1,
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RhinoFaults {

    internal static RhinoFaults Current { get; } = new();

    private readonly string? _alerts = RhinoPlatform.AlertLog;
    private long _seen;
    private ImmutableArray<Exception> _faults = [];

    internal bool Pending => !_faults.IsEmpty || UnreadLog is not null;

    private FileInfo? UnreadLog
        => _alerts is { } alerts && new FileInfo(alerts) is { Exists: true } log && log.Length > Interlocked.Read(ref _seen) ? log : null;

    internal void Reported(string source, Exception exception)
        => ImmutableInterlocked.Update(ref _faults, static (held, raised) => held.Add(raised), new InvalidOperationException(source, exception));

    internal IO<Unit> Checked(string phase, Action<string> write)
        => IO.lift(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true)).OnMainThread
            .Map(captured => toSeq(captured).Iter(write))
            .Bind(_ => IO.lift(() => Check(phase)));

    internal Unit Check(string phase)
        => (toSeq(ImmutableInterlocked.InterlockedExchange(ref _faults, [])) + Refused()) switch {
            { IsEmpty: true } => unit,
            var raised => throw new AggregateException($"Rhino reported faults {phase}", raised),
        };

    private Seq<Exception> Refused()
        => Optional(UnreadLog).Map(log => {
            using StreamReader reader = new(log.Open(FileMode.Open, FileAccess.Read, FileShare.ReadWrite));
            reader.BaseStream.Position = Interlocked.Read(ref _seen);
            string records = reader.ReadToEnd();
            _ = Interlocked.Exchange(ref _seen, reader.BaseStream.Position);
            return toSeq(records.Split('\n', StringSplitOptions.RemoveEmptyEntries)).Map(static alert => (Exception)new InvalidOperationException(alert));
        }).IfNone([]);
}

internal sealed class RhinoStartup {

    private readonly TaskCompletionSource _completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Atom<(bool Initialized, Option<bool> Allowed)> _state = Atom((Initialized: false, Allowed: Option<bool>.None));

    internal bool Ready => _completion.Task.IsCompletedSuccessfully;

    internal void Initialized(bool canSave) => Settled(_state.Swap(held => (true, held.Allowed | Some(canSave))));

    internal void LicenseChanged(object? sender, LicenseStateChangedEventArgs args) {
        _ = when(!args.CallingRhinoCommonAllowed && Ready, IO.lift(static () => RhinoFaults.Current.Reported(
            nameof(RhinoApp.LicenseStateChanged), new InvalidOperationException("Rhino no longer permits licensed operations.")))).As().Run();
        Settled(_state.Swap(held => (held.Initialized, Some(args.CallingRhinoCommonAllowed))));
    }

    internal bool Failed(Exception error) => _completion.TrySetException(error);

    internal Task WaitAsync(CancellationToken cancellation)
        => _completion.Task.WaitAsync(Debugger.IsAttached ? Timeout.InfiniteTimeSpan : TimeSpan.FromMinutes(2), TimeProvider.System, cancellation);

    private void Settled((bool Initialized, Option<bool> Allowed) state)
        => _ = when(state.Initialized && state.Allowed.Exists(static allowed => allowed), IO.lift(() => { _ = _completion.TrySetResult(); })).As().Run();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static partial class RhinoPlatform {

    // --- [CONFIGURATION]

    internal static RhinoMode Mode { get; } = Enum.Parse<RhinoMode>(Option(nameof(RhinoMode)));

    internal static Version SdkBuild { get; } = Version.Parse(Option("RhinoSdkBuild"));

    internal static string Option(string name)
        => AppContext.GetData(name) as string is { Length: > 0 } value
            ? value
            : throw new InvalidOperationException($"Runtime configuration option '{name}' is required.");

    // --- [PLATFORM]

    internal static partial string? AlertLog { get; }

    internal static partial IDisposable? Prepare(string application, string scratchPrefix, string hostKind);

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

    // --- [LIFETIME]

    internal static bool Booted => s_booted.Ready;

    internal static IO<Unit> Boot
        => IO.liftVAsync(static environment => {
            s_requested.Set();
            return new ValueTask(s_booted.WaitAsync(environment.Token)).ToUnit();
        });

    internal static IO<T> Finished<T>(IO<T> work, string phase, Action<string> write)
        => (from ran in work.Try().runFin.As()
            from faults in RhinoFaults.Current.Checked(phase, write).Try().runFin.As()
            from stopped in Stopped.Try().runFin.As()
            select (ran, faults, stopped).Apply(static (value, _, _) => value).As())
        .Bind(static outcome => IO.lift(outcome));

    private static IO<Unit> Stopped
        => IO.liftVAsync(static environment => {
            _ = s_shutdownRequested.TrySetResult();
            return new ValueTask(s_stopped.Task.WaitAsync(environment.Token)).ToUnit();
        });

    // --- [DOCUMENTS]

    internal static IO<RhinoDoc> Opened
        => IO.lift(static () => Conversions.Required(RhinoPlatform.Mode switch {
            RhinoMode.Headless => RhinoDoc.CreateHeadless(file3dmTemplatePath: null),
            RhinoMode.Interface => RhinoPlatform.Untitled(),
        }));

    internal static IO<Unit> Closed(RhinoDoc doc) => IO.lift(() => RhinoPlatform.Close(doc, HostKind));

    // --- [SESSIONS]

    internal static IO<Unit> Bound(Either<Skin, PlugIn> host) => use(Session.Bind(host, typeof(RhinoProcess).Assembly, NullLogger.Instance), static _ => Session.Close);

    internal static IO<Unit> Native
        => from id in IO.lift(static () => PlugIn.IdFromName("Grasshopper2"))
           from loaded in Products.Accepted(() => PlugIn.LoadPlugIn(id))
           from plugIn in IO.lift(() => Conversions.Required(PlugIn.Find(id)))
           from bound in Bound(plugIn)
           select bound;

    // --- [ENTRY]

    private static partial Task<int> RunAsync(string[] args, string launchDirectory);

    [STAThread]
    private static int Main(string[] args) {
        string launchDirectory = Environment.CurrentDirectory;
        using IDisposable? profile = RhinoPlatform.Prepare(RhinoPlatform.Option("RhinoApplication"), $"rasm-rhino-{HostKind}-", HostKind);
        using JoinableTaskContext mainThread = new();
        JoinableTask<int> run = mainThread.Factory.RunAsync(() => Task.Run(() => RunAsync(args, launchDirectory), CancellationToken.None));
        using WaitHandle completed = ((IAsyncResult)run.Task).AsyncWaitHandle;
        Func<int, int> ended = WaitHandle.WaitAny([s_requested.WaitHandle, completed]) is 0 && !run.Task.IsCompleted ? Started(run.Task) : static status => status;
        int status = run.Join(CancellationToken.None);
        Environment.CurrentDirectory = launchDirectory;
        profile?.Dispose();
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
            _ = (Build: RhinoApp.Version, Unattended: RhinoApp.IsRunningHeadless == (RhinoPlatform.Mode is RhinoMode.Headless) && RhinoApp.IsOnMainThread && RhinoApp.IsRunningUnattended) switch {
                (Version build, _) when build.Major != RhinoPlatform.SdkBuild.Major || build < RhinoPlatform.SdkBuild =>
                    throw new InvalidOperationException($"Rhino {build} must match the major version of RhinoCommon {RhinoPlatform.SdkBuild} and meet its minimum build."),
                (_, false) => throw new InvalidOperationException($"Rhino did not start in unattended {RhinoPlatform.Mode} mode on the main thread."),
                _ => unit,
            };
            _ = when(!RhinoApp.CanSave && RhinoPlatform.Mode is RhinoMode.Interface, IO.lift(RhinoPlatform.RequestWindowedLicense)).As().Run();
            _ = RhinoFaults.Current.Check("during startup");
            s_booted.Initialized(RhinoApp.CanSave);
            RhinoPlatform.Pump(core, Task.WhenAny(run, s_shutdownRequested.Task), HostKind);
            return unit;
        } finally {
            RhinoApp.LicenseStateChanged -= s_booted.LicenseChanged;
            HostUtils.OnExceptionReport -= RhinoFaults.Current.Reported;
        }
    }
}
