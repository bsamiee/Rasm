using System.Collections.Generic;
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

internal readonly record struct ForkHandle<T>(IO<T> Await, IO<T> Join);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class HostSession {
    internal HostSession(
        SessionSlot slot, Option<Either<Skin, PlugIn>> host, Assembly assembly, ActivitySource activities, ILogger logger,
        EnvIO scope, JoinableTaskCollection pending, IDisposable hangNotifications, Fin<Guid> product, Fin<NativeSession> native) {
        Slot = slot;
        Host = host;
        Assembly = assembly;
        Activities = activities;
        Logger = logger;
        Scope = scope;
        Pending = pending;
        Starting = pending.Context.CreateFactory(pending);
        HangNotifications = hangNotifications;
        Product = product;
        Native = native;
    }

    internal SessionSlot Slot { get; }

    internal EnvIO Scope { get; }

    internal JoinableTaskCollection Pending { get; }

    internal JoinableTaskFactory Starting { get; }

    internal IDisposable HangNotifications { get; }

    internal Fin<NativeSession> Native { get; }

    internal Fin<PersistentSettings> Settings
        => Host.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(PersistentSettings)))
            .Bind(static host => host.Match(
                Left: static skin => Conversions.Required(skin.Settings),
                Right: static plugIn => Conversions.Required(plugIn.Settings)));

    public Option<Either<Skin, PlugIn>> Host { get; }

    public Assembly Assembly { get; }

    public ActivitySource Activities { get; }

    public ILogger Logger { get; }

    public Fin<Guid> Product { get; }

    public Fin<PlugIn> PlugIn
        => Host.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(PlugIn)))
            .Bind(static host => host.Match<Fin<PlugIn>>(Left: static skin => Fault.Of(RhinoReason.Mismatched, skin.GetType()), Right: static plugIn => plugIn));

    public IO<Unit> Close => Session.Release(this);

    public Fin<T> Run<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => Session.RunIn(this, work, operation, link);

    public Task<Fin<T>> StartAsync<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => Session.StartInAsync(this, work, operation, link);
}

internal enum SessionSlotKind { PlugIn, Skin, Anonymous }

internal enum SessionLifecycle { Opening, Live, Closing, Closed }

internal sealed class SessionSlot(SessionSlotKind kind, Option<Either<Skin, PlugIn>> host, Assembly assembly, Fin<Guid> product) {
    private SessionLifecycle _phase = SessionLifecycle.Opening;
    private HostSession? _session;
    private Lazy<JoinableTask<Fin<Unit>>>? _closing;
    private bool _cancelPending;
    private int _enqueuing;
    private readonly AsyncManualResetEvent _drained = new(initialState: true);

    internal SessionSlotKind Kind { get; } = kind;

    internal Option<Either<Skin, PlugIn>> Host { get; } = host;

    internal Assembly Assembly { get; } = assembly;

    internal Fin<Guid> Product { get; } = product;

    internal bool IsLive => _phase is SessionLifecycle.Live && _session is not null;

    internal bool IsClosingOrOpening => _phase is SessionLifecycle.Opening or SessionLifecycle.Closing;

    internal HostSession? LiveSession => _phase is SessionLifecycle.Live ? _session : null;

    internal bool TryPublish(HostSession session) => !_cancelPending && _phase is SessionLifecycle.Opening
        ? ignore((_session, _phase) = (session, SessionLifecycle.Live)).Return(anything: true)
        : ignore(_phase = SessionLifecycle.Closed).Return(anything: false);

    internal bool AbortOpening() => _phase is SessionLifecycle.Opening && ignore(_phase = SessionLifecycle.Closed).Return(anything: true);

    internal Option<Lazy<JoinableTask<Fin<Unit>>>> BeginClosing(Func<SessionSlot, HostSession, JoinableTask<Fin<Unit>>> start)
        => (_phase, _session) switch {
            (SessionLifecycle.Opening, _) => ignore(_cancelPending = true).Return(Option<Lazy<JoinableTask<Fin<Unit>>>>.None),
            (SessionLifecycle.Live, { } session) => ignore(_phase = SessionLifecycle.Closing).Return(
                Some(_closing = new Lazy<JoinableTask<Fin<Unit>>>(() => start(this, session), LazyThreadSafetyMode.ExecutionAndPublication))),
            (SessionLifecycle.Closing, _) => Optional(_closing),
            (SessionLifecycle.Closed, _) or (SessionLifecycle.Live, null) => None,
        };

    internal void MarkClosed() => _phase = SessionLifecycle.Closed;

    internal bool TryBeginStart()
        => IsLive && fun(() => {
            _enqueuing++;
            _drained.Reset();
        })().Return(anything: true);

    internal void EndStart() {
        _enqueuing--;
        Conversions.Present(_enqueuing is 0, _drained).Iter(static signal => signal.Set());
    }

    internal Task WaitForEnqueuingAsync() => _drained.WaitAsync(CancellationToken.None);
}

public static class Session {

    // --- [STATE]

    private static readonly Lazy<JoinableTaskContext> s_threading = new(static () => new JoinableTaskContext());
    private static readonly Lock s_gate = new();
    private static readonly List<SessionSlot> s_slots = [];
    private static readonly System.Threading.AsyncLocal<HostSession?> s_ambient = new();
    private static readonly ThreadLocal<int> s_blockingDepth = new(static () => 0);
    private static readonly AsyncSemaphore s_headlessGate = new(1);

    private static Option<HostSession> ResolvePrimary() {
        lock (s_gate) return Optional(s_ambient.Value).Filter(static bound => bound.Slot.IsLive) || PrimaryLiveLocked();
    }

    private static Option<HostSession> PrimaryLiveLocked()
        => Optional(s_slots.Where(static slot => slot.IsLive).MinBy(static slot => slot.Kind)?.LiveSession);

    private static IO<JoinableTaskContext> Threading
        => IO.liftVAsync(static async environment => {
            if (s_threading.IsValueCreated || RhinoApp.IsOnMainThread) return s_threading.Value;
            if (Application.Instance is { } app)
                return await app.InvokeAsync(static () => s_threading.Value).WaitAsync(environment.Token).ConfigureAwait(false);
            if (!RhinoApp.IsRunningHeadless) {
                TaskCompletionSource<Fin<JoinableTaskContext>> ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
                RhinoApp.InvokeOnUiThread(() => ignore(ready.TrySetResult(Try.lift(static () => s_threading.Value).Run())));
                return (await ready.Task.WaitAsync(environment.Token).ConfigureAwait(false)).ThrowIfFail();
            }

            using AsyncSemaphore.Releaser held = await s_headlessGate.EnterAsync(environment.Token).ConfigureAwait(false);
            return s_threading.Value;
        });

    private static Fin<HostSession> Current => ResolvePrimary().ToFin(Fault.Of(RhinoReason.Unavailable, typeof(Session)));

    public static Fin<PlugIn> PlugIn => Current.Bind(static session => session.PlugIn);

    public static Fin<Assembly> Assembly => Current.Map(static bound => bound.Assembly);

    public static Fin<Guid> Product => Current.Bind(static bound => bound.Product);

    public static Fin<ActivitySource> Activities => Current.Map(static bound => bound.Activities);

    public static Fin<ILogger> Logger => Current.Map(static bound => bound.Logger);

    internal static Fin<PersistentSettings> Settings => Current.Bind(static bound => bound.Settings);

    internal static Fin<NativeSession> Native => Current.Bind(static bound => bound.Native);

    // --- [LIFECYCLE]

    public static Fin<HostSession> For(Assembly assembly) {
        lock (s_gate) return Optional(s_slots.Find(slot => slot.IsLive && ReferenceEquals(slot.Assembly, assembly))?.LiveSession)
            .ToFin(Fault.Of(RhinoReason.Unavailable, assembly));
    }

    public static IO<T> With<T>(HostSession session, IO<T> work)
        => IO.liftVAsync(async environment => {
            HostSession? prior = s_ambient.Value;
            s_ambient.Value = session;
            try {
                return await work.RunAsync(environment).ConfigureAwait(false);
            } finally {
                s_ambient.Value = prior;
            }
        });

    public static IO<HostSession> Open(Either<Skin, PlugIn> host, Assembly assembly, ILogger log)
        => OpenCore(
            host.IsLeft ? SessionSlotKind.Skin : SessionSlotKind.PlugIn,
            Some(host),
            Conversions.Identified(host.Match(Left: static skin => skin.GetType(), Right: static plugIn => plugIn.GetType()).Assembly),
            assembly,
            log);

    public static IO<Unit> Bind(Either<Skin, PlugIn> host, Assembly assembly, ILogger log) => Open(host, assembly, log).Map(unit);

    public static IO<T> Use<T>(Guid product, Assembly assembly, ILogger log, IO<T> work)
        => (from identity in IO.lift(Fault.Unless(product != Guid.Empty, RhinoReason.Invalid, product).Map(_ => product))
            from session in Scopes.Acquired(OpenCore(SessionSlotKind.Anonymous, None, identity, assembly, log), Release)
            from result in With(session, work)
            select result).Bracket();

    private static IO<HostSession> OpenCore(SessionSlotKind kind, Option<Either<Skin, PlugIn>> host, Fin<Guid> product, Assembly assembly, ILogger log) {
        return Threading.Bind(OpenOnMainThread);

        IO<HostSession> OpenOnMainThread(JoinableTaskContext threading)
            => (from identity in IO.lift(assembly.GetName)
                from name in IO.lift(Conversions.Required(identity.Name))
                from slot in Scopes.Acquired(IO.lift(Reserved), static slot => IO.lift(() => {
                    lock (s_gate) return ignore(slot.AbortOpening() && s_slots.Remove(slot));
                }))
                from activities in use(() => new ActivitySource(name, identity.Version?.ToString()))
                from scope in use(static () => EnvIO.New(token: CancellationToken.None))
                from hangNotifications in use(() => new MainThreadWaits(threading).Register())
                from native in Scopes.Acquired(IO.lift<Fin<NativeSession>>(() => product.Bind(NativeSession.Open)),
                    static opened => IO.lift(() => opened.Iter(static held => held.Dispose())).OnMainThread)
                let created = new HostSession(slot, host, assembly, activities, log, scope, threading.CreateCollection(), hangNotifications, product, native)
                from published in IO.lift(() => Published(slot, created))
                select published).BracketFail().OnMainThread;

        Fin<SessionSlot> Reserved() {
            lock (s_gate) {
                SessionSlot candidate = new(kind, host, assembly, product);
                return s_slots.Exists(existing => (kind is SessionSlotKind.Skin && existing.Kind is SessionSlotKind.Skin)
                        || ReferenceEquals(existing.Assembly, assembly)
                        || (product.IsSucc && existing.Product.IsSucc && (Guid)product == (Guid)existing.Product))
                    ? Fault.Of(RhinoReason.Taken, assembly) : fun(() => s_slots.Add(candidate))().Return(candidate);
            }
        }

        Fin<HostSession> Published(SessionSlot slot, HostSession created) {
            lock (s_gate) return slot.TryPublish(created) ? created : ignore(s_slots.Remove(slot)).Return(Fault.Of(RhinoReason.Unavailable, assembly));
        }
    }

    public static IO<Unit> Close
        => IO.lift(static () => {
            HostSession? ambient = s_ambient.Value;
            lock (s_gate) {
                return ambient is not null && (ambient.Slot.IsLive || ambient.Slot.IsClosingOrOpening)
                    ? ambient.Slot.BeginClosing(StartReleaseAsync).ToSeq()
                    : toSeq(s_slots).Choose(static slot => slot.BeginClosing(StartReleaseAsync)).Strict();
            }
        }).Bind(JoinClosing).Uninterrupted;

    public static IO<Unit> Release(HostSession session)
        => IO.lift(() => {
            lock (s_gate) return session.Slot.BeginClosing(StartReleaseAsync).ToSeq();
        }).Bind(JoinClosing).Uninterrupted;

    public static IO<Unit> Release(Assembly assembly)
        => IO.lift(() => {
            lock (s_gate) return Optional(s_slots.Find(slot => ReferenceEquals(slot.Assembly, assembly)))
                .Bind(static slot => slot.BeginClosing(StartReleaseAsync)).ToSeq();
        }).Bind(JoinClosing).Uninterrupted;

    private static IO<Unit> JoinClosing(Seq<Lazy<JoinableTask<Fin<Unit>>>> tasks)
        => tasks.IsEmpty
            ? unitIO
            : Calls.Each(tasks.Map(static task => IO.liftAsync(() => task.Value.JoinAsync(CancellationToken.None)).Bind(static outcome => IO.lift(outcome)))).Map(unit);

    private static JoinableTask<Fin<Unit>> StartReleaseAsync(SessionSlot slot, HostSession session)
        => session.Pending.Context.Factory.RunAsync(() => RanAsync(
            ReleaseCore(slot, session).Ensuring(IO.lift(() => {
                lock (s_gate) {
                    s_slots.Remove(slot);
                    slot.MarkClosed();
                }
            })), CancellationToken.None));

    private static IO<Unit> ReleaseCore(SessionSlot slot, HostSession bound)
        => (Calls.Each(Seq(
                IO.liftAsync(() => bound.Scope.Source.CancelAsync().ToUnit()),
                IO.liftAsync(() => slot.WaitForEnqueuingAsync().ToUnit()),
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
        => ResolvePrimary().Match(Some: bound => Joined(With(bound, Traced(bound, operation, link, Reported(bound, operation, work)))), None: () => Joined(work));

    internal static Fin<T> RunIn<T>(HostSession session, IO<T> work, string operation, Option<TraceLink> link) {
        lock (s_gate)
            if (!session.Slot.IsLive) return Fault.Of(RhinoReason.Unavailable, operation);
        return Joined(With(session, Traced(session, operation, link, Reported(session, operation, work))));
    }

    private static Fin<Option<HostSession>> Reserve(string operation) {
        lock (s_gate) {
            HostSession? ambient = s_ambient.Value;
            return ambient is { Slot.IsClosingOrOpening: true }
                ? Fault.Of(RhinoReason.Unavailable, operation)
                : (Optional(ambient).Filter(static bound => bound.Slot.IsLive) || PrimaryLiveLocked()).Match<Fin<Option<HostSession>>>(
                    Some: bound => bound.Slot.TryBeginStart() ? Some(bound) : Fault.Of(RhinoReason.Unavailable, operation),
                    None: () => s_slots.Exists(static slot => slot.IsClosingOrOpening)
                        ? Fault.Of(RhinoReason.Unavailable, operation) : Option<HostSession>.None);
        }
    }

    public static Task<Fin<T>> StartAsync<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => Reserve(operation).Match(
            Succ: held => held.Match(Some: bound => StartedAsync(bound, work, operation, link).Task, None: () => Task.Run(() => RanAsync(work, CancellationToken.None))),
            Fail: static error => Task.FromResult<Fin<T>>(error));

    internal static Task<Fin<T>> StartInAsync<T>(HostSession session, IO<T> work, string operation, Option<TraceLink> link) {
        bool reserved;
        lock (s_gate) reserved = session.Slot.TryBeginStart();
        return reserved ? StartedAsync(session, work, operation, link).Task : Task.FromResult<Fin<T>>(Fault.Of(RhinoReason.Unavailable, operation));
    }

    private static JoinableTask<Fin<T>> StartedAsync<T>(HostSession bound, IO<T> work, string operation, Option<TraceLink> link) {
        try {
            return bound.Starting.RunAsync(async () => {
                await Task.Yield().ConfigureAwait(false);
                return await RanAsync(With(bound, Traced(bound, operation, link, Reported(bound, operation, work))), bound.Scope.Token).ConfigureAwait(false);
            });
        } finally {
            lock (s_gate) bound.Slot.EndStart();
        }
    }

    public static Unit Failed(Error error, [CallerMemberName] string operation = "") => ResolvePrimary().Iter(bound => bound.Logger.Failed(error, operation));

    public static IO<T> Waited<T>(Func<CancellationToken, Task<T>> wait, [CallerMemberName] string operation = "")
        => IO.lift(() => Fault.Unless(
                !((s_blockingDepth.IsValueCreated && s_blockingDepth.Value > 0)
                    || (s_threading.IsValueCreated && s_threading.Value.IsMainThreadBlocked())),
                RhinoReason.Unavailable,
                operation))
            .Bind(_ => IO.liftAsync(environment => wait(environment.Token)));

    public static IO<Task<Fin<T>>> Detached<T>(IO<T> work)
        => from environment in IO.env
           select DetachedAsync(work, environment.Token);

    private static Task<Fin<T>> DetachedAsync<T>(IO<T> work, CancellationToken token) {
        HostSession? bound = null;
        HostSession? ambient = s_ambient.Value;
        lock (s_gate) {
            if (ambient?.Slot.TryBeginStart() is true) bound = ambient;
            else if (PrimaryLiveLocked().Match(Some: static live => live.Slot.TryBeginStart() ? live : null, None: static () => null) is { } primary) bound = primary;
        }

        async Task<Fin<T>> RunCoreAsync(CancellationToken effective) {
            try {
                using JoinableTaskContext.RevertRelevance relevance = s_threading.IsValueCreated ? s_threading.Value.SuppressRelevance() : default;
                return await RanAsync(work, effective).ConfigureAwait(false);
            } catch (OperationCanceledException) {
                return Fin.Fail<T>(Errors.Cancelled);
            }
        }

        if (bound is null) return Task.Run(() => RunCoreAsync(token), CancellationToken.None);
        try {
            return bound.Starting.RunAsync(async () => {
                await Task.Yield().ConfigureAwait(false);
                using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(token, bound.Scope.Token);
                return await RunCoreAsync(linked.Token).ConfigureAwait(false);
            }).Task;
        } finally {
            lock (s_gate) bound.Slot.EndStart();
        }
    }

    internal static IO<Unit> StartJoined(IO<Unit> work, IO<Unit> previous, [CallerArgumentExpression(nameof(work))] string operation = "") {
        IO<Unit> scheduled = previous >> work;
        return Reserve(operation).Match(
            Succ: held => held.Match(
                Some: bound => {
                    JoinableTask<Fin<Unit>> started = StartedAsync(bound, scheduled, operation, None);
                    return IO.liftAsync(() => started.JoinAsync(CancellationToken.None).ToUnit());
                },
                None: () => {
                    Task<Fin<Unit>> unowned = Task.Run(() => RanAsync(scheduled, CancellationToken.None));
                    return IO.liftAsync(() => unowned.WaitAsync(CancellationToken.None).ToUnit());
                }),
            Fail: _ => previous);
    }

    internal static IO<ForkHandle<T>> StartFork<T>(IO<T> body, EnvIO scope)
        => IO.lift(() => {
            if (s_threading.IsValueCreated) {
                JoinableTaskFactory factory = ResolvePrimary().Match(Some: static bound => bound.Starting, None: static () => s_threading.Value.Factory);
                JoinableTask<Fin<T>> joined = factory.RunAsync(async () => {
                    await Task.Yield().ConfigureAwait(false);
                    return await RanAsync(body, scope).ConfigureAwait(false);
                });
                return new ForkHandle<T>(
                    IO.liftAsync(env => joined.JoinAsync(env.Token)).Bind(static outcome => IO.lift(outcome)),
                    IO.liftAsync(() => joined.JoinAsync(CancellationToken.None)).Bind(static outcome => IO.lift(outcome)));
            }

            Task<Fin<T>> task = Task.Run(() => RanAsync(body, scope), CancellationToken.None);
            return new ForkHandle<T>(
                IO.liftAsync(env => task.WaitAsync(env.Token)).Bind(static outcome => IO.lift(outcome)),
                IO.liftAsync(() => task.WaitAsync(CancellationToken.None)).Bind(static outcome => IO.lift(outcome)));
        });

    internal static IO<Unit> PostHeadless(IO<Unit> work)
        => IO.liftVAsync(async environment => {
            using AsyncSemaphore.Releaser held = await s_headlessGate.EnterAsync(environment.Token).ConfigureAwait(false);
            return await work.RunAsync(environment).ConfigureAwait(false);
        });

    internal static Fin<T> Joined<T>(IO<T> work) => work.Blocking.RunSafe();

    private static Task<Fin<T>> RanAsync<T>(IO<T> work, CancellationToken token) => IO.liftVAsync(() => work.RunAsync(token)).RunSafeAsync().AsTask();

    private static Task<Fin<T>> RanAsync<T>(IO<T> work, EnvIO scope) => IO.liftVAsync(() => work.RunAsync(scope)).RunSafeAsync().AsTask();

    private static IO<T> Traced<T>(HostSession bound, string operation, Option<TraceLink> link, IO<T> work)
        => link.Map(traced => bound.Activities.Span(operation, work, traced.Kind, traced.Parent)).IfNone(() => bound.Activities.Span(operation, work));

    private static IO<T> Reported<T>(HostSession bound, string operation, IO<T> work)
        => work | @catch(error => unless(bound.Scope.Token.IsCancellationRequested,
            IO.lift(() => bound.Logger.Failed(error, operation, annotateActivity: false))).As() >> IO.fail<T>(error));

    // --- [THREADS]

    extension<T>(IO<T> work) {
        public IO<T> OnMainThread => IO.liftVAsync(environment => RhinoApp.IsOnMainThread ? work.RunAsync(environment) : SwitchedAsync(work, environment));

        public IO<T> Scoped(Option<EnvIO> scope = default) => IO.liftVAsync(environment => work.RunAsync((scope || ResolvePrimary().Map(static bound => bound.Scope)).IfNone(environment)));

        internal IO<T> Blocking
            => IO.lift(environment => {
                int prior = s_blockingDepth.Value;
                s_blockingDepth.Value = prior + 1;
                try {
                    return s_threading.IsValueCreated
                        ? s_threading.Value.Factory.Run(() => work.RunAsync(environment).AsTask())
                        : work.Run(environment);
                } finally {
                    s_blockingDepth.Value = prior;
                }
            });

        public IO<T> Scoped(Resources resources)
            => IO.env.Bind(environment => use(() => EnvIO.New(resources, environment.Token, environment.Source, environment.SyncContext))
                .Bind(scope => IO.liftVAsync(_ => work.RunAsync(scope))).Bracket());
    }

    private static async ValueTask<T> SwitchedAsync<T>(IO<T> work, EnvIO environment) {
        if (Application.Instance is null && RhinoApp.IsRunningHeadless) {
            using AsyncSemaphore.Releaser held = await s_headlessGate.EnterAsync(environment.Token).ConfigureAwait(false);
            return await work.RunAsync(environment).ConfigureAwait(false);
        }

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
