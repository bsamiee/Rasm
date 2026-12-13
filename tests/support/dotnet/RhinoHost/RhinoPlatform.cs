using System.Runtime.CompilerServices;
using Microsoft.VisualStudio.Threading;
using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.InProcess;

namespace Rasm.Rhino.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RhinoMode {
    Headless = 0,
    Interface = 1,
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RhinoFaults {

    internal static RhinoFaults Current { get; } = new();

    private int _seen;
    private ImmutableArray<Exception> _faults = [];

    internal bool Pending => !_faults.IsEmpty;

    internal void Reported(string source, Exception exception) =>
        ImmutableInterlocked.Update(ref _faults, static (held, raised) => held.Add(raised), new InvalidOperationException(source, exception));

    internal IO<Unit> Checked(string phase, Action<string> write) =>
        IO.lift(static () => RhinoApp.CapturedCommandWindowStrings(clearBuffer: true)).OnUiThread()
            .Map(captured => toSeq(captured).Iter(write))
            .Bind(_ => IO.lift(() => Check(phase)));

    internal Unit Check(string phase) =>
        (toSeq(ImmutableInterlocked.InterlockedExchange(ref _faults, [])) + Refused()) switch {
            { IsEmpty: true } => unit,
            var raised => throw new AggregateException($"Rhino reported faults {phase}", raised),
        };

    private Seq<Exception> Refused() {
        Seq<string> logged = Environment.GetEnvironmentVariable("RASM_RHINO_ALERTS") is { } path && File.Exists(path) ? toSeq(File.ReadAllLines(path)) : [];
        return logged.Skip(Interlocked.Exchange(ref _seen, logged.Count)).Map(static alert => (Exception)new InvalidOperationException(alert));
    }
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

    internal Task WaitAsync(CancellationToken cancellation) => _completion.Task.WaitAsync(cancellation);

    private void Settled((bool Initialized, Option<bool> Allowed) state) =>
        _ = when(state.Initialized && state.Allowed.Exists(static allowed => allowed), IO.lift(() => { _ = _completion.TrySetResult(); })).As().Run();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static partial class RhinoPlatform {

    // --- [CONFIGURATION]

    internal static RhinoMode Mode { get; } = Enum.Parse<RhinoMode>(Option(nameof(RhinoMode)));

    internal static Version SdkBuild { get; } = Version.Parse(Option("RhinoSdkBuild"));

    internal static string Option(string name) =>
        AppContext.GetData(name) as string is { Length: > 0 } value
            ? value
            : throw new InvalidOperationException($"Runtime configuration option '{name}' is required.");

    // --- [PLATFORM]

    internal static partial IDisposable? Prepare(string application, string scratchPrefix, string hostKind);

    internal static partial IDisposable? Reserve(string hostKind);

    internal static partial void RequestWindowedLicense();

    internal static partial void Pump(RhinoCore core, Task work, string hostKind);

    internal static partial void EndHostedProcess(int status);

    internal static partial RhinoDoc? Untitled();

    internal static partial void Close(RhinoDoc doc, string hostKind);
}

internal static partial class RhinoProcess {

    private static readonly TaskCompletionSource s_requested = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static readonly RhinoStartup s_booted = new();
    private static readonly TaskCompletionSource s_shutdownRequested = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private static readonly TaskCompletionSource s_stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);

    // --- [LIFETIME]

    internal static bool Booted => s_booted.Ready;

    internal static IO<Unit> Boot =>
        IO.liftVAsync(static environment => {
            _ = s_requested.TrySetResult();
            return new ValueTask(s_booted.WaitAsync(environment.Token)).ToUnit();
        });

    internal static IO<A> Finished<A>(IO<A> work, string phase, Action<string> write) =>
        (from ran in work.Try().runFin.As()
         from faults in RhinoFaults.Current.Checked(phase, write).Try().runFin.As()
         from stopped in Stopped.Try().runFin.As()
         select (ran, faults, stopped).Apply(static (value, _, _) => value).As())
        .Bind(static outcome => IO.lift(outcome));

    private static IO<Unit> Stopped =>
        IO.liftVAsync(static _ => {
            _ = s_shutdownRequested.TrySetResult();
            return new ValueTask(s_stopped.Task).ToUnit();
        });

    // --- [DOCUMENTS]

    internal static IO<RhinoDoc> Opened =>
        IO.lift(static () => Conversions.Required(RhinoPlatform.Mode switch {
            RhinoMode.Headless => RhinoDoc.CreateHeadless(file3dmTemplatePath: null),
            RhinoMode.Interface => RhinoPlatform.Untitled(),
        }));

    internal static IO<Unit> Closed(RhinoDoc doc) => IO.lift(() => RhinoPlatform.Close(doc, HostKind));

    // --- [ENTRY]

    internal static int Run(string[] args, Func<string[], Task<int>> work) {
        (Func<int, int> ended, int status) = Joined(args, work);
        return ended(status);
    }

    private static (Func<int, int> Ended, int Status) Joined(string[] args, Func<string[], Task<int>> work) {
        using IDisposable? profile = RhinoPlatform.Prepare(RhinoPlatform.Option("RhinoApplication"), $"rasm-rhino-{HostKind}-", HostKind);
        using JoinableTaskContext mainThread = new();
        JoinableTask<int> run = mainThread.Factory.RunAsync(() => Task.Run(() => work(args), CancellationToken.None));
        Func<int, int> ended = Task.WaitAny(s_requested.Task, run.Task) switch {
            0 => Started(run.Task),
            _ => static status => status,
        };
        return (ended, run.Join(CancellationToken.None));
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static Func<int, int> Started(Task<int> run) =>
        Try.lift(static () => Optional(RhinoPlatform.Reserve(HostKind))).Run().Match(
            Succ: lease => Hosted(run, lease),
            Fail: static error => {
                _ = s_booted.Failed(error.ToException());
                return static (int status) => status;
            });

    private static Func<int, int> Hosted(Task<int> run, Option<IDisposable> lease) {
        _ = (Try.lift(() => Pumped(run)).Run(), Try.lift(static () => RhinoFaults.Current.Check(s_booted.Ready ? "during shutdown" : "during startup")).Run())
            .Apply(static (_, _) => unit).As()
            .Match(
                Succ: static _ => s_stopped.TrySetResult(),
                Fail: static error => error.ToException() switch {
                    var fault when s_booted.Failed(fault) => true,
                    var fault when s_shutdownRequested.Task.IsCompleted => s_stopped.TrySetException(fault),
                    var fault => throw new InvalidOperationException($"The Rhino {HostKind} host faulted after its run completed.", fault),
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
