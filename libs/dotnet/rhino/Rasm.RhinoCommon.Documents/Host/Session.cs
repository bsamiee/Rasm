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

internal sealed class SessionSlot(SessionSlotKind kind, Option<Either<Skin, PlugIn>> host, Assembly assembly, Fin<Guid> product) {
    private closed record Lifecycle {
        internal sealed record Opening(bool Cancelled) : Lifecycle;
        internal sealed record Live(HostSession Owner) : Lifecycle;
        internal sealed record Closing(Lazy<JoinableTask<Fin<Unit>>> Completion) : Lifecycle;
        internal sealed record Closed : Lifecycle;
    }

    private static readonly Lifecycle s_closed = new Lifecycle.Closed();
    private Lifecycle _state = new Lifecycle.Opening(Cancelled: false);
    private int _enqueuing;
    private readonly AsyncManualResetEvent _drained = new(initialState: true);

    internal SessionSlotKind Kind { get; } = kind;

    internal Option<Either<Skin, PlugIn>> Host { get; } = host;

    internal Assembly Assembly { get; } = assembly;

    internal Fin<Guid> Product { get; } = product;

    internal bool IsLive => _state is Lifecycle.Live;

    internal bool IsClosingOrOpening => _state is Lifecycle.Opening or Lifecycle.Closing;

    internal HostSession? LiveSession => (_state as Lifecycle.Live)?.Owner;

    internal bool TryPublish(HostSession session)
        => (_state = _state switch {
            Lifecycle.Opening { Cancelled: false } => new Lifecycle.Live(session),
            Lifecycle.Opening => s_closed,
            Lifecycle.Live or Lifecycle.Closing or Lifecycle.Closed => _state,
        }) is Lifecycle.Live { Owner: var published } && ReferenceEquals(published, session);

    internal bool AbortOpening() {
        bool opening = _state is Lifecycle.Opening;
        _state = opening ? s_closed : _state;
        return opening;
    }

    internal Option<Lazy<JoinableTask<Fin<Unit>>>> BeginClosing(Func<SessionSlot, HostSession, JoinableTask<Fin<Unit>>> start) {
        _state = _state switch {
            Lifecycle.Opening { Cancelled: false } => new Lifecycle.Opening(Cancelled: true),
            Lifecycle.Live { Owner: var owner } => new Lifecycle.Closing(new(() => start(this, owner))),
            Lifecycle.Opening or Lifecycle.Closing or Lifecycle.Closed => _state,
        };
        return Optional((_state as Lifecycle.Closing)?.Completion);
    }

    internal void MarkClosed() => _state = s_closed;

    internal Option<HostSession> BeginStart()
        => Optional(LiveSession).Map(owner => {
            _enqueuing++;
            _drained.Reset();
            return owner;
        });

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
        lock (s_gate) return LiveLocked(s_ambient.Value);
    }

    private static Option<HostSession> LiveLocked(HostSession? ambient)
        => Optional(ambient).Filter(static bound => bound.Slot.IsLive)
           || Optional(s_slots.Where(static slot => slot.IsLive).MinBy(static slot => slot.Kind)?.LiveSession);

    private static IO<JoinableTaskContext> Threading
        => IO.liftVAsync(static environment => s_threading.IsValueCreated || RhinoApp.IsOnMainThread
            ? ValueTask.FromResult(s_threading.Value)
            : Application.Instance switch {
                { } app => new(app.InvokeAsync(static () => s_threading.Value).WaitAsync(environment.Token)),
                null when RhinoApp.IsRunningHeadless => HeadlessAsync(IO.lift(static () => s_threading.Value), environment),
                null => RhinoThreadingAsync(environment.Token),
            });

    private static async ValueTask<JoinableTaskContext> RhinoThreadingAsync(CancellationToken cancellation) {
        TaskCompletionSource<Fin<JoinableTaskContext>> ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
        RhinoApp.InvokeOnUiThread(() => ignore(ready.TrySetResult(Try.lift(static () => s_threading.Value).Run())));
        return (await ready.Task.WaitAsync(cancellation).ConfigureAwait(false)).ThrowIfFail();
    }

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
        Fin<Unit> live;
        lock (s_gate) live = Fault.Unless(session.Slot.IsLive, RhinoReason.Unavailable, operation);
        return live.Bind(_ => Joined(With(session, Traced(session, operation, link, Reported(session, operation, work)))));
    }

    private static Fin<Option<HostSession>> Reserve(string operation) {
        lock (s_gate) {
            HostSession? ambient = s_ambient.Value;
            return ambient is { Slot.IsClosingOrOpening: true }
                ? Fault.Of(RhinoReason.Unavailable, operation)
                : LiveLocked(ambient).Match<Fin<Option<HostSession>>>(
                    Some: bound => bound.Slot.BeginStart().ToFin(Fault.Of(RhinoReason.Unavailable, operation)).Map(static started => Some(started)),
                    None: () => s_slots.Exists(static slot => slot.IsClosingOrOpening)
                        ? Fault.Of(RhinoReason.Unavailable, operation) : Option<HostSession>.None);
        }
    }

    public static Task<Fin<T>> StartAsync<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => Reserve(operation).Match(
            Succ: held => held.Match(Some: bound => StartedAsync(bound, work, operation, link).Task, None: () => Task.Run(() => RanAsync(work, CancellationToken.None))),
            Fail: static error => Task.FromResult<Fin<T>>(error));

    internal static Task<Fin<T>> StartInAsync<T>(HostSession session, IO<T> work, string operation, Option<TraceLink> link) {
        Option<HostSession> reserved;
        lock (s_gate) reserved = session.Slot.BeginStart();
        return reserved.Match(
            Some: bound => StartedAsync(bound, work, operation, link).Task,
            None: () => Task.FromResult<Fin<T>>(Fault.Of(RhinoReason.Unavailable, operation)));
    }

    private static JoinableTask<Fin<T>> StartedAsync<T>(HostSession bound, IO<T> work, string operation, Option<TraceLink> link)
        => EnqueueAsync(bound, () => RanAsync(With(bound, Traced(bound, operation, link, Reported(bound, operation, work))), bound.Scope.Token));

    private static JoinableTask<Fin<T>> EnqueueAsync<T>(HostSession owner, Func<Task<Fin<T>>> run) {
        try {
            return owner.Starting.RunAsync(async () => {
                await Task.Yield().ConfigureAwait(false);
                return await run().ConfigureAwait(false);
            });
        } finally {
            lock (s_gate) owner.Slot.EndStart();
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
        Option<HostSession> reserved;
        lock (s_gate) reserved = LiveLocked(s_ambient.Value).Bind(static bound => bound.Slot.BeginStart());
        return reserved.Match(
            Some: owner => EnqueueAsync(owner, () => RunLinkedAsync(owner.Scope.Token)).Task,
            None: () => Task.Run(() => RunCoreAsync(token), CancellationToken.None));

        async Task<Fin<T>> RunLinkedAsync(CancellationToken owner) {
            using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(token, owner);
            return await RunCoreAsync(linked.Token).ConfigureAwait(false);
        }

        async Task<Fin<T>> RunCoreAsync(CancellationToken effective) {
            try {
                using JoinableTaskContext.RevertRelevance relevance = s_threading.IsValueCreated ? s_threading.Value.SuppressRelevance() : default;
                return await RanAsync(work, effective).ConfigureAwait(false);
            } catch (OperationCanceledException) {
                return Fin.Fail<T>(Errors.Cancelled);
            }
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
        => IO.lift(() => s_threading.IsValueCreated ? JoinedFork(body, scope) : Forked<T>(Task.Run(() => RanAsync(body, scope)).WaitAsync));

    private static ForkHandle<T> JoinedFork<T>(IO<T> body, EnvIO scope) {
        JoinableTaskFactory factory = ResolvePrimary().Match(Some: static bound => bound.Starting, None: static () => s_threading.Value.Factory);
        JoinableTask<Fin<T>> joined = factory.RunAsync(async () => {
            await Task.Yield().ConfigureAwait(false);
            return await RanAsync(body, scope).ConfigureAwait(false);
        });
        return Forked<T>(joined.JoinAsync);
    }

    private static ForkHandle<T> Forked<T>(Func<CancellationToken, Task<Fin<T>>> wait)
        => new(IO.liftAsync(env => wait(env.Token)).Bind(static outcome => IO.lift(outcome)),
            IO.liftAsync(() => wait(CancellationToken.None)).Bind(static outcome => IO.lift(outcome)));

    internal static IO<Unit> PostHeadless(IO<Unit> work) => IO.liftVAsync(environment => HeadlessAsync(work, environment));

    private static async ValueTask<T> HeadlessAsync<T>(IO<T> work, EnvIO environment) {
        using AsyncSemaphore.Releaser held = await s_headlessGate.EnterAsync(environment.Token).ConfigureAwait(false);
        return await work.RunAsync(environment).ConfigureAwait(false);
    }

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
        public IO<T> OnMainThread => IO.liftVAsync(environment => RhinoApp.IsOnMainThread switch {
            true => work.RunAsync(environment),
            false when Application.Instance is null && RhinoApp.IsRunningHeadless => HeadlessAsync(work, environment),
            false => SwitchedAsync(work, environment),
        });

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
