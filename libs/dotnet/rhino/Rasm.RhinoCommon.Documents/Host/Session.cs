using System.Diagnostics;
using System.Diagnostics.Tracing;
using System.Reflection;
using System.Runtime.CompilerServices;
using Eto.Forms;
using Microsoft.VisualStudio.Threading;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TraceLink(ActivityContext Parent, ActivityKind Kind = ActivityKind.Internal);

// --- [SERVICES] ------------------------------------------------------------------------

public static class Session {

    // --- [STATE]

    private sealed record Bound(Option<Either<Skin, PlugIn>> Host, Assembly Assembly, ActivitySource Activities, ILogger Logger,
        EnvIO Scope, JoinableTaskCollection Pending, IDisposable HangNotifications, Fin<Guid> Product, Fin<NativeSession> Native) {
        public JoinableTaskFactory Starting { get; } = Pending.Context.CreateFactory(Pending);
    }

    private closed record State {
        public sealed record Idle : State;

        public sealed record Live(Bound Bound) : State;

        public sealed record Closing(Lazy<JoinableTask<Fin<Unit>>> Done) : State;
    }

    private static readonly Lazy<JoinableTaskContext> s_threading = new(static () => new JoinableTaskContext());
    private static readonly Lock s_gate = new();
    private static readonly Atom<State> s_state = Atom<State>(new State.Idle());

    private static Option<Bound> Active => s_state.Value is State.Live { Bound: var bound } ? Some(bound) : None;

    private static IO<JoinableTaskContext> Threading
        => IO.liftVAsync(static async environment => s_threading.IsValueCreated || RhinoApp.IsOnMainThread
            ? s_threading.Value
            : await Application.Instance.InvokeAsync(static () => s_threading.Value).WaitAsync(environment.Token).ConfigureAwait(false));

    private static Fin<Bound> Current => Active.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(Session)));

    public static Fin<PlugIn> PlugIn
        => Current.Bind(static bound => bound.Host.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(PlugIn)))
            .Bind(static host => host.Match<Fin<PlugIn>>(Left: static skin => Fault.Of(RhinoReason.Mismatched, skin.GetType()), Right: static plugIn => plugIn)));

    public static Fin<Assembly> Assembly => Current.Map(static bound => bound.Assembly);

    public static Fin<Guid> Product => Current.Bind(static bound => bound.Product);

    public static Fin<ActivitySource> Activities => Current.Map(static bound => bound.Activities);

    public static Fin<ILogger> Logger => Current.Map(static bound => bound.Logger);

    internal static Fin<PersistentSettings> Settings
        => Current.Bind(static bound => bound.Host.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(PersistentSettings)))
            .Bind(static host => host.Match(
                Left: static skin => Conversions.Required(skin.Settings),
                Right: static plugIn => Conversions.Required(plugIn.Settings))));

    internal static Fin<NativeSession> Native => Current.Bind(static bound => bound.Native);

    // --- [LIFECYCLE]

    public static IO<Unit> Bind(Either<Skin, PlugIn> host, Assembly assembly, ILogger log)
        => Bind(Some(host), Conversions.Identified(host.Match(Left: static skin => skin.GetType(), Right: static plugIn => plugIn.GetType()).Assembly), assembly, log);

    public static IO<T> Use<T>(Guid product, Assembly assembly, ILogger log, IO<T> work)
        => (from identity in IO.lift(Fault.Unless(product != Guid.Empty, RhinoReason.Invalid, product).Map(_ => product))
            from bound in Scopes.Acquired(Bind(None, identity, assembly, log), static _ => Close)
            from result in work
            select result).Bracket();

    private static IO<Unit> Bind(Option<Either<Skin, PlugIn>> host, Fin<Guid> product, Assembly assembly, ILogger log)
        => Threading.Bind(threading => IO.lift(() => {
            AssemblyName identity = assembly.GetName();
            lock (s_gate)
                return s_state.Value is not State.Idle
                    ? Fault.Of(RhinoReason.Taken, assembly)
                    : Conversions.Required(identity.Name).Map(name => {
                        Bound created = new(host, assembly, new ActivitySource(name, identity.Version?.ToString()), log,
                            EnvIO.New(token: CancellationToken.None), threading.CreateCollection(), new MainThreadWaits(threading).Register(),
                            product, product.Bind(NativeSession.Open));
                        return ignore(s_state.Swap(_ => new State.Live(created)));
                    });
        }).OnMainThread);

    public static IO<Unit> Close
        => IO.lift(static () => {
            lock (s_gate)
                return s_state.Swap(static held => held switch {
                    State.Live { Bound: var bound } => new State.Closing(new(() => bound.Pending.Context.Factory.RunAsync(() =>
                        RanAsync(Release(bound).Ensuring(IO.lift(static () => {
                            lock (s_gate) return ignore(s_state.Swap(static _ => new State.Idle()));
                        })), CancellationToken.None)))),
                    State.Idle or State.Closing => held,
                });
        }).Bind(static state => state switch {
            State.Closing { Done: var task } => IO.liftAsync(() => task.Value.JoinAsync(CancellationToken.None)).Bind(static outcome => IO.lift(outcome)),
            State.Idle or State.Live => unitIO,
        }).Uninterrupted;

    private static IO<Unit> Release(Bound bound)
        => (Calls.Each(Seq(
                IO.liftAsync(() => bound.Scope.Source.CancelAsync().ToUnit()),
                IO.liftAsync(() => bound.Pending.JoinTillEmptyAsync(CancellationToken.None).ToUnit()),
                IO.lift(bound.Scope.DisposeResources),
                bound.Native.Traverse(static native => IO.lift(native.Dispose).OnMainThread).As().Map(unit),
                IO.lift(bound.Scope.DisposeNonResources),
                IO.lift(bound.HangNotifications.Dispose),
                IO.lift(bound.Activities.Dispose))).Map(unit)
            | @catch(error => IO.lift(() => bound.Logger.Failed(error, nameof(Close))) >> IO.fail<Unit>(error)))
        .Ensuring(when(bound.Host.IsSome, IO.lift(() => Optional(bound.Logger as IDisposable).Iter(static held => held.Dispose()))).As())
        .Uninterrupted;

    // --- [EXECUTION]

    public static Fin<T> Run<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => Active.Match(Some: bound => Joined(Traced(bound, operation, link, Reported(bound, operation, work))), None: () => Joined(work));

    public static Task<Fin<T>> StartAsync<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default) {
        lock (s_gate)
            return s_state.Value switch {
                State.Idle => Task.Run(() => RanAsync(work, CancellationToken.None)),
                State.Closing => Task.FromResult<Fin<T>>(Fault.Of(RhinoReason.Unavailable, operation)),
                State.Live { Bound: var bound } => bound.Starting.RunAsync(async () => {
                    await Task.Yield().ConfigureAwait(false);
                    return await RanAsync(Traced(bound, operation, link, Reported(bound, operation, work)), bound.Scope.Token).ConfigureAwait(false);
                }).Task,
            };
    }

    public static Unit Failed(Error error, [CallerMemberName] string operation = "") => Active.Iter(bound => bound.Logger.Failed(error, operation));

    public static IO<T> Waited<T>(Func<CancellationToken, Task<T>> wait, [CallerMemberName] string operation = "")
        => IO.lift(() => Fault.Unless(!s_threading.IsValueCreated || !s_threading.Value.IsMainThreadBlocked(), RhinoReason.Unavailable, operation))
            .Bind(_ => IO.liftAsync(environment => wait(environment.Token)));

    public static IO<Task<Fin<T>>> Detached<T>(IO<T> work)
        => from environment in IO.env
           select Task.Run(async () => {
               using JoinableTaskContext.RevertRelevance relevance = s_threading.IsValueCreated ? s_threading.Value.SuppressRelevance() : default;
               return await RanAsync(work, environment.Token).ConfigureAwait(false);
           }, environment.Token);

    internal static Fin<T> Joined<T>(IO<T> work) => work.Blocking.RunSafe();

    private static Task<Fin<T>> RanAsync<T>(IO<T> work, CancellationToken token) => IO.liftVAsync(() => work.RunAsync(token)).RunSafeAsync().AsTask();

    private static IO<T> Traced<T>(Bound bound, string operation, Option<TraceLink> link, IO<T> work)
        => link.Map(traced => bound.Activities.Span(operation, work, traced.Kind, traced.Parent)).IfNone(() => bound.Activities.Span(operation, work));

    private static IO<T> Reported<T>(Bound bound, string operation, IO<T> work)
        => work | @catch(error => unless(bound.Scope.Token.IsCancellationRequested,
            IO.lift(() => bound.Logger.Failed(error, operation, annotateActivity: false))).As() >> IO.fail<T>(error));

    // --- [THREADS]

    extension<T>(IO<T> work) {
        public IO<T> OnMainThread => IO.liftVAsync(environment => s_threading.IsValueCreated && s_threading.Value.IsOnMainThread ? work.RunAsync(environment) : SwitchedAsync(work, environment));

        public IO<T> Scoped(Option<EnvIO> scope = default) => IO.liftVAsync(environment => work.RunAsync((scope || Active.Map(static bound => bound.Scope)).IfNone(environment)));

        internal IO<T> Blocking
            => IO.lift(environment => s_threading.IsValueCreated
                ? s_threading.Value.Factory.Run(() => work.RunAsync(environment).AsTask())
                : work.Run(environment));

        public IO<T> Scoped(Resources resources)
            => IO.env.Bind(environment => use(() => EnvIO.New(resources, environment.Token, environment.Source, environment.SyncContext))
                .Bind(scope => IO.liftVAsync(_ => work.RunAsync(scope))).Bracket());
    }

    private static async ValueTask<T> SwitchedAsync<T>(IO<T> work, EnvIO environment) {
        JoinableTaskContext threading = await Threading.RunAsync(environment).ConfigureAwait(false);
        await threading.Factory.SwitchToMainThreadAsync(environment.Token);
        return await work.RunAsync(environment).ConfigureAwait(false);
    }
}

file sealed class MainThreadWaits(JoinableTaskContext context) : JoinableTaskContextNode(context) {
    internal IDisposable Register() => RegisterOnHangDetected();

    protected override void OnHangDetected(JoinableTaskContext.HangDetails details) {
        if (IsOnMainThread && HostResponsiveness.Events.IsEnabled(EventLevel.Warning, EventKeywords.None))
            HostResponsiveness.Events.MainThreadWaiting(details.HangId.ToString(), details.HangDuration.TotalMilliseconds, details.NotificationCount);
    }

    protected override void OnFalseHangDetected(TimeSpan hangDuration, Guid hangId) {
        if (IsOnMainThread && HostResponsiveness.Events.IsEnabled(EventLevel.Informational, EventKeywords.None))
            HostResponsiveness.Events.MainThreadResumed(hangId.ToString(), hangDuration.TotalMilliseconds);
    }
}

[EventSource(Name = "Managed-Host-Responsiveness")]
file sealed class HostResponsiveness : EventSource {
    internal static HostResponsiveness Events { get; } = new();

    [Event(1, Level = EventLevel.Warning)]
    public void MainThreadWaiting(string waitId, double elapsedMilliseconds, int notificationCount) => WriteEvent(1, waitId, elapsedMilliseconds, notificationCount);

    [Event(2, Level = EventLevel.Informational)]
    public void MainThreadResumed(string waitId, double elapsedMilliseconds) => WriteEvent(2, waitId, elapsedMilliseconds);
}
