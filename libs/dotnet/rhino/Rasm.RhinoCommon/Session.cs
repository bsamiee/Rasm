using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.Tracing;
using System.Reflection;
using System.Runtime.CompilerServices;
using Eto.Forms;
using Microsoft.VisualStudio.Threading;
using Rasm.ClangSharp;
using Rasm.RhinoCommon.Bindings;
using Rasm.Traversals;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TraceLink(ActivityContext Parent, ActivityKind Kind = ActivityKind.Internal);

internal sealed record StartedWork<T>(Task<Fin<T>> Task, Func<CancellationToken, Task<Fin<T>>> Join) {
    internal StartedWork(Task<Fin<T>> running) : this(running, running.WaitAsync) { }

    internal StartedWork(JoinableTask<Fin<T>> running) : this(running.Task, running.JoinAsync) { }

    internal IO<T> Await => IO.liftAsync(environment => Join(environment.Token)).Bind(static outcome => IO.lift(outcome));
}

public sealed class HostSession {
    internal SessionRegistration Registration { get; }
    public EnvIO Scope { get; }
    internal JoinableTaskCollection Pending { get; }
    internal JoinableTaskFactory Starting { get; }
    internal IDisposable HangNotifications { get; }
    internal Fin<NativeResource> Native { get; }
    public ActivitySource Activities { get; }
    public ILogger Logger { get; }

    internal HostSession(
        SessionRegistration slot, ActivitySource activities, ILogger logger, EnvIO scope,
        JoinableTaskCollection pending, IDisposable hangNotifications, Fin<NativeResource> native) {
        Registration = slot;
        Activities = activities;
        Logger = logger;
        Scope = scope;
        Pending = pending;
        Starting = pending.Context.CreateFactory(pending);
        HangNotifications = hangNotifications;
        Native = native;
    }

    public Option<Either<Skin, PlugIn>> Host => Registration.Host;
    public Assembly Assembly => Registration.Assembly;
    public Fin<Guid> Product => Registration.Product;

    internal Fin<PersistentSettings> Settings
        => Host.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(PersistentSettings)))
            .Bind(static host => host.Match(
                Left: static skin => Conversions.Required(skin.Settings),
                Right: static plugIn => Conversions.Required(plugIn.Settings)));

    public Fin<PlugIn> PlugIn
        => Host.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(PlugIn)))
            .Bind(static host => host.Match<Fin<PlugIn>>(Left: static skin => Fault.Of(RhinoReason.Mismatched, skin.GetType()), Right: static plugIn => plugIn));

    public bool IsLive => Registration.IsLive;
    public IO<Unit> Close => Session.Closed(slot => ReferenceEquals(Registration, slot));

    public Fin<Unit> Shutdown() => Session.Joined(Close);

    public Fin<T> Shutdown<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "")
        => (Run(work, operation), Shutdown()).Apply(static (result, _) => result).As();

    public Fin<T> Run<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => Session.Run(work, operation, link, this);

    public Task<Fin<T>> StartAsync<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => Session.StartAsync(work, operation, link, this);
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

internal sealed class SessionRegistration(Option<Either<Skin, PlugIn>> host, Assembly assembly, Fin<Guid> product) {
    private closed record Lifecycle {
        internal sealed record Opening(bool Cancelled) : Lifecycle;
        internal sealed record Live(HostSession Owner) : Lifecycle;
        internal sealed record Closing(Lazy<JoinableTask<Fin<Unit>>> Completion, bool Draining = false) : Lifecycle;
        internal sealed record Closed : Lifecycle;
    }

    private static readonly Lifecycle s_closed = new Lifecycle.Closed();

    private volatile Lifecycle _state = new Lifecycle.Opening(Cancelled: false);
    private int _enqueuing;
    private readonly AsyncManualResetEvent _drained = new(initialState: true);

    internal Option<Either<Skin, PlugIn>> Host { get; } = host;
    internal Assembly Assembly { get; } = assembly;
    internal Fin<Guid> Product { get; } = product;

    internal bool IsSkin => Host.Exists(static registered => registered.IsLeft);
    internal (bool Unbound, bool Skin) Priority => (Host.IsNone, IsSkin);
    internal bool IsLive => _state is Lifecycle.Live;
    internal bool AcceptsCleanup => _state is Lifecycle.Live or Lifecycle.Closing { Draining: false };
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

    internal Option<Lazy<JoinableTask<Fin<Unit>>>> BeginClosing(Func<HostSession, JoinableTask<Fin<Unit>>> start) {
        _state = _state switch {
            Lifecycle.Opening { Cancelled: false } => new Lifecycle.Opening(Cancelled: true),
            Lifecycle.Live { Owner: var owner } => new Lifecycle.Closing(new(() => start(owner))),
            Lifecycle.Opening or Lifecycle.Closing or Lifecycle.Closed => _state,
        };
        return Optional((_state as Lifecycle.Closing)?.Completion);
    }

    internal void Drain() => _state = _state is Lifecycle.Closing closing ? closing with { Draining = true } : _state;

    internal void MarkClosed() => _state = s_closed;

    internal void BeginStart() {
        _enqueuing++;
        _drained.Reset();
    }

    internal void EndStart() {
        _enqueuing--;
        Conversions.Present(_enqueuing is 0, _drained).Iter(static signal => signal.Set());
    }

    internal Task WaitForEnqueuingAsync() => _drained.WaitAsync(CancellationToken.None);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Session {
    private sealed class ActiveRun(SessionRegistration slot, ActiveRun? parent) {
        private volatile bool _completed;

        internal bool Contains(SessionRegistration target) => (!_completed && ReferenceEquals(slot, target)) || parent?.Contains(target) is true;

        internal void Complete() => _completed = true;
    }

    private static readonly Lazy<JoinableTaskContext> s_threading = new(static () => new JoinableTaskContext());
    private static readonly Lazy<JoinableTaskCollection> s_unbound = new(static () => s_threading.Value.CreateCollection());
    private static readonly Lazy<ReentrantSemaphore> s_commandGate = new(static () => ReentrantSemaphore.Create(1, s_threading.Value, ReentrantSemaphore.ReentrancyMode.Freeform));
    private static readonly Lock s_gate = new();
    private static readonly List<SessionRegistration> s_registrations = [];
    private static readonly System.Threading.AsyncLocal<HostSession?> s_ambient = new();
    private static readonly System.Threading.AsyncLocal<ActiveRun?> s_active = new();
    private static readonly ThreadLocal<int> s_blockingDepth = new(static () => 0);
    private static readonly ReentrantSemaphore s_headlessGate = ReentrantSemaphore.Create(mode: ReentrantSemaphore.ReentrancyMode.Freeform);

    private static Option<HostSession> ResolvePrimary() {
        lock (s_gate) return s_ambient.Value is { } bound && IsExecuting(bound.Registration) ? Some(bound) : LiveLocked(Optional(s_ambient.Value));
    }

    private static Option<HostSession> LiveLocked(Option<HostSession> ambient)
        => ambient.Match(
            Some: static session => Conversions.Present(session.Registration.IsLive, session),
            None: static () => Optional(s_registrations.Where(static slot => slot.IsLive).MinBy(static slot => slot.Priority)?.LiveSession));

    // --- [ACCESS]

    public static IO<Option<HostSession>> Owner
        => IO.lift(static () => {
            lock (s_gate) return Optional(s_ambient.Value) || LiveLocked(None);
        });

    public static Fin<HostSession> Current => ResolvePrimary().ToFin(Fault.Of(RhinoReason.Unavailable, typeof(Session)));
    public static Fin<PlugIn> PlugIn => Current.Bind(static session => session.PlugIn);
    public static Fin<Assembly> Assembly => Current.Map(static bound => bound.Assembly);
    public static Fin<Guid> Product => Current.Bind(static bound => bound.Product);
    public static Fin<ActivitySource> Activities => Current.Map(static bound => bound.Activities);
    public static Fin<ILogger> Logger => Current.Map(static bound => bound.Logger);
    public static Fin<PersistentSettings> Settings => Current.Bind(static bound => bound.Settings);
    internal static Fin<NativeResource> Native => Current.Bind(static bound => bound.Native);

    // --- [LIFECYCLE]

    public static Fin<HostSession> For(Assembly assembly) {
        lock (s_gate) return Optional(s_registrations.Find(slot => slot.IsLive && ReferenceEquals(slot.Assembly, assembly))?.LiveSession)
            .ToFin(Fault.Of(RhinoReason.Unavailable, assembly));
    }

    public static IO<T> With<T>(Option<HostSession> owner, IO<T> work) => owner.Match(Some: session => work.Holding(s_ambient, session), None: () => work);

    public static IO<HostSession> Open(Either<Skin, PlugIn> host, Assembly assembly, ILogger log)
        => OpenCore(
            Some(host),
            Conversions.Identified(host.Match(Left: static skin => skin.GetType(), Right: static plugIn => plugIn.GetType()).Assembly),
            assembly,
            log);

    public static IO<HostSession> Open(Guid product, Assembly assembly, ILogger log)
        => IO.lift(Fault.Unless(product != Guid.Empty, RhinoReason.Invalid, product)).Bind(_ => OpenCore(None, product, assembly, log));

    public static Fin<HostSession> Open(IO<HostSession> open, Func<HostSession, IO<Unit>> configure)
        => Run(open, nameof(Open)).Bind(owner => owner.Run(unitIO.Bind(_ => configure(owner)).Scoped(Some(owner.Scope)), nameof(Open)).Match(
            Succ: _ => owner,
            Fail: error => owner.Shutdown().Match<Fin<HostSession>>(Succ: _ => error, Fail: cleanup => error + cleanup)));

    public static IO<T> Use<T>(Guid product, Assembly assembly, ILogger log, IO<T> work)
        => Scopes.Acquired(Open(product, assembly, log), static session => session.Close).Bind(session => With(session, work)).Bracket();

    private static IO<HostSession> OpenCore(Option<Either<Skin, PlugIn>> host, Fin<Guid> product, Assembly assembly, ILogger log) {
        return Threading.Bind(OpenOnMainThread);

        IO<HostSession> OpenOnMainThread(JoinableTaskContext threading)
            => (from identity in IO.lift(assembly.GetName)
                from name in IO.lift(Conversions.Required(identity.Name))
                from slot in Scopes.Acquired(IO.lift(Reserved), static slot => IO.lift(() => {
                    lock (s_gate) return ignore(slot.AbortOpening() && s_registrations.Remove(slot));
                }))
                from activities in use(() => new ActivitySource(name, identity.Version?.ToString()))
                from scope in use(static () => EnvIO.New(token: CancellationToken.None))
                from hangNotifications in use(() => new MainThreadWaits(threading).Register())
                from native in Scopes.Acquired(IO.lift<Fin<NativeResource>>(() => product.Bind(NativeSession.Open)),
                    static opened => IO.lift(() => opened.Iter(static held => held.Dispose())).OnMainThread)
                let created = new HostSession(slot, activities, log, scope, threading.CreateCollection(), hangNotifications, native)
                from published in IO.lift(() => Published(created))
                select published).BracketFail().OnMainThread;

        Fin<SessionRegistration> Reserved() {
            lock (s_gate) {
                SessionRegistration candidate = new(host, assembly, product);
                return s_registrations.Exists(existing => (candidate.IsSkin && existing.IsSkin)
                        || ReferenceEquals(existing.Assembly, assembly)
                        || (product.IsSucc && existing.Product.IsSucc && (Guid)product == (Guid)existing.Product))
                    ? Fault.Of(RhinoReason.Taken, assembly) : fun(() => s_registrations.Add(candidate))().Return(candidate);
            }
        }

        Fin<HostSession> Published(HostSession created) {
            lock (s_gate) return created.Registration.TryPublish(created) ? created : ignore(s_registrations.Remove(created.Registration)).Return(Fault.Of(RhinoReason.Unavailable, assembly));
        }
    }

    public static IO<Unit> Close
        => IO.lift(static () => s_ambient.Value)
            .Bind(static ambient => ambient?.Close ?? Closed(static _ => true).Ensuring(IO.liftAsync(static () => s_unbound.IsValueCreated
                ? s_unbound.Value.JoinTillEmptyAsync(CancellationToken.None).ToUnit() : Task.FromResult(unit)))).Uninterrupted;

    internal static void Retire(IO<Unit> cleanup, Option<HostSession> requested) {
        Option<HostSession> owner;
        lock (s_gate) {
            owner = (requested || Optional(s_ambient.Value) || LiveLocked(None)).Filter(static session =>
                session.Registration.AcceptsCleanup || IsExecuting(session.Registration));
            JoinableTaskFactory factory = owner.Map(static bound => bound.Starting).IfNone(static () => s_threading.Value.CreateFactory(s_unbound.Value));
            using AsyncFlowControl flow = ExecutionContext.IsFlowSuppressed() ? default : ExecutionContext.SuppressFlow();
            _ = factory.RunAsync(() => Task.Run(() => factory.RunAsync(ReleaseAsync).JoinAsync(CancellationToken.None), CancellationToken.None));
        }

        async Task ReleaseAsync() {
            Fin<Unit> outcome = await RanAsync(Tracking(owner, cleanup), CancellationToken.None).ConfigureAwait(false);
            _ = outcome.IfFail(error => owner.Match(
                Some: bound => bound.Logger.Failed(error, nameof(Retire)),
                None: () => { Trace.TraceError(error.ToString()); return unit; }));
        }
    }

    internal static IO<Unit> Closed(Func<SessionRegistration, bool> matches) {
        return IO.liftAsync(() => Task.WhenAll(Closing()
                .Map(static closing => (closing.Registration, Task: closing.Task.Value)).Strict()
                .Filter(static closing => !IsExecuting(closing.Registration))
                .Select(static closing => closing.Task.JoinAsync(CancellationToken.None))))
            .Bind(static results => results.Select(static outcome => IO.lift(outcome)).RunEvery()).Uninterrupted;

        Seq<(SessionRegistration Registration, Lazy<JoinableTask<Fin<Unit>>> Task)> Closing() {
            lock (s_gate) return toSeq(s_registrations).Filter(matches).Choose(static slot =>
                slot.BeginClosing(StartReleaseAsync).Map(task => (slot, task))).Strict();
        }
    }

    private static JoinableTask<Fin<Unit>> StartReleaseAsync(HostSession session)
        => session.Pending.Context.Factory.RunAsync(async () => {
            await Task.Yield().ConfigureAwait(false);
            return await RanAsync(Tracking(session, ReleaseCore(session).Ensuring(IO.lift(() => {
                lock (s_gate) {
                    s_registrations.Remove(session.Registration);
                    session.Registration.MarkClosed();
                }
            }))), CancellationToken.None).ConfigureAwait(false);
        });

    private static IO<Unit> ReleaseCore(HostSession bound)
        => (Seq(
                IO.liftAsync(() => bound.Scope.Source.CancelAsync().ToUnit()),
                IO.liftAsync(() => bound.Registration.WaitForEnqueuingAsync().ToUnit()),
                IO.liftAsync(() => bound.Pending.JoinTillEmptyAsync(CancellationToken.None).ToUnit()),
                Scopes.Disposed(bound.Scope),
                IO.lift(() => { lock (s_gate) bound.Registration.Drain(); }),
                IO.liftAsync(() => bound.Pending.JoinTillEmptyAsync(CancellationToken.None).ToUnit()),
                bound.Native.Traverse(static native => IO.lift(native.Dispose).OnMainThread).As().Map(unit),
                IO.lift(bound.Scope.DisposeNonResources),
                IO.lift(bound.HangNotifications.Dispose),
                IO.lift(bound.Activities.Dispose)).RunEvery()
            | @catch(error => IO.lift(() => bound.Logger.Failed(error, nameof(Close))) >> IO.fail<Unit>(error)))
        .Ensuring(when(bound.Host.IsSome, IO.lift(() => Optional(bound.Logger as IDisposable).Iter(static held => held.Dispose()))).As())
        .Uninterrupted;

    // --- [EXECUTION]

    public static Fin<T> Run<T>(
        IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default, Option<HostSession> owner = default)
        => Joined(IO.lift(() => Reserve(operation, owner)).Bind(held => held
            .Map(bound => IO.liftAsync(environment => Enqueued(bound, () => bound.Starting.RunAsync(
                    () => RanAsync(Owned(bound, work.Bracket(), operation, link), environment))).JoinAsync(CancellationToken.None))
                .Bind(static outcome => IO.lift(outcome)))
            .IfNone(work)));

    private static Fin<Option<HostSession>> Reserve(string operation, Option<HostSession> requested) {
        lock (s_gate) {
            Option<HostSession> ambient = requested || Optional(s_ambient.Value);
            Option<HostSession> live = LiveLocked(ambient);
            live.Iter(static bound => bound.Registration.BeginStart());
            return live.IsNone && (ambient.IsSome || s_registrations.Exists(static slot => slot.IsClosingOrOpening))
                ? Fault.Of(RhinoReason.Unavailable, operation) : live;
        }
    }

    public static Task<Fin<T>> StartAsync<T>(
        IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default, Option<HostSession> owner = default)
        => OutcomeAsync(Begin(work, operation, link, owner));

    private static Fin<StartedWork<T>> Begin<T>(IO<T> work, string operation, Option<TraceLink> link, Option<HostSession> owner)
        => Begin(operation, owner, held => held.Match(
            Some: bound => RanAsync(Owned(bound, work, operation, link), bound.Scope.Token),
            None: () => RanAsync(work, CancellationToken.None)));

    private static Task<Fin<T>> OutcomeAsync<T>(Fin<StartedWork<T>> started) => started.Match(Succ: static work => work.Task, Fail: static error => Task.FromResult<Fin<T>>(error));

    private static Fin<StartedWork<T>> Begin<T>(string operation, Option<HostSession> owner, Func<Option<HostSession>, Task<Fin<T>>> run) {
        return Reserve(operation, owner).Map(held => held.Match(
            Some: bound => new StartedWork<T>(Enqueued(bound, () => bound.Starting.RunAsync(() => DeferredAsync(held)))),
            None: () => s_threading.IsValueCreated
                ? new StartedWork<T>(s_threading.Value.Factory.RunAsync(() => DeferredAsync(held)))
                : new StartedWork<T>(Task.Run(() => run(held)))));

        async Task<Fin<T>> DeferredAsync(Option<HostSession> held) {
            await Task.Yield().ConfigureAwait(false);
            return await run(held).ConfigureAwait(false);
        }
    }

    internal static IO<T> Shared<T>(HostSession owner, IO<T> body) {
        AsyncLazy<T> shared = new(() => Tracking(owner, body).RunAsync(owner.Scope).AsTask(), owner.Starting);
        return IO.liftVAsync(scope => Reserve(nameof(Scopes.PerSession), owner).Match(
            Succ: _ => new ValueTask<T>(Enqueued(owner, () => shared.GetValueAsync(scope.Token))),
            Fail: error => IO.fail<T>(error).RunAsync(scope)));
    }

    private static T Enqueued<T>(HostSession owner, Func<T> start) {
        try {
            return start();
        } finally {
            lock (s_gate) owner.Registration.EndStart();
        }
    }

    private static bool IsExecuting(SessionRegistration slot) => s_active.Value?.Contains(slot) is true;

    private static IO<T> Owned<T>(HostSession owner, IO<T> work, string operation, Option<TraceLink> link) {
        TraceLink traced = link.IfNone(static () => new TraceLink(default));
        return Tracking(owner, owner.Activities.Span(operation, work | @catch(error => unless(owner.Scope.Token.IsCancellationRequested,
            IO.lift(() => owner.Logger.Failed(error, operation, annotateActivity: false))).As() >> IO.fail<T>(error)), traced.Kind, traced.Parent));
    }

    private static IO<T> Tracking<T>(Option<HostSession> owner, IO<T> work)
        => owner.Match(
            Some: bound => IO.lift(() => new ActiveRun(bound.Registration, s_active.Value))
                .Bind(run => With(bound, work).Holding(s_active, run).Ensuring(IO.lift(run.Complete))),
            None: () => work);

    public static Unit Failed(Error error, [CallerMemberName] string operation = "") => ResolvePrimary().Iter(bound => bound.Logger.Failed(error, operation));

    public static IO<T> Waited<T>(AsyncLazy<T> pending, [CallerMemberName] string operation = "")
        => pending.IsValueFactoryCompleted ? IO.lift(scope => pending.GetValue(scope.Token)) : Waited(pending.GetValueAsync, operation);

    public static IO<T> Waited<T>(Func<CancellationToken, Task<T>> wait, [CallerMemberName] string operation = "")
        => Waitable(operation) >> IO.liftAsync(environment => wait(environment.Token));

    internal static IO<Unit> Waitable(string operation)
        => IO.lift(() => Fault.Unless(
                !((s_blockingDepth.IsValueCreated && s_blockingDepth.Value > 0)
                    || (s_threading.IsValueCreated && s_threading.Value.IsMainThreadBlocked())),
                RhinoReason.Unavailable,
                operation));

    public static IO<Task<Fin<T>>> Detached<T>(IO<T> work)
        => IO.lift(environment => OutcomeAsync(Begin(nameof(Detached), None, async held => {
            using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(
                environment.Token, held.Map(static owner => owner.Scope.Token).IfNone(CancellationToken.None));
            try {
                using JoinableTaskContext.RevertRelevance relevance = s_threading.IsValueCreated ? s_threading.Value.SuppressRelevance() : default;
                return await RanAsync(Tracking(held, work), linked.Token).ConfigureAwait(false);
            } catch (OperationCanceledException) {
                return Errors.Cancelled;
            }
        })));

    public static IO<Unit> StartJoined(IO<Unit> work, IO<Unit> previous, [CallerArgumentExpression(nameof(work))] string operation = "")
        => Begin(previous >> work, operation, None, None)
            .Match(Succ: static started => IO.liftAsync(() => started.Join(CancellationToken.None).ToUnit()), Fail: _ => previous);

    internal static Fin<StartedWork<T>> StartFork<T>(IO<T> body, EnvIO scope)
        => Begin(nameof(StartFork), None, async held => {
            await using ConfiguredAsyncDisposable stopping = held.Map(owner => owner.Scope.Token.Register(scope.Source.Cancel)).IfNone(default(CancellationTokenRegistration)).ConfigureAwait(false);
            return await RanAsync(Tracking(held, body), scope).ConfigureAwait(false);
        });

    private static ValueTask<T> HeadlessAsync<T>(IO<T> work, EnvIO environment)
        => s_headlessGate.ExecuteAsync(() => work.RunAsync(environment), environment.Token);

    internal static IO<T> SerializedCommand<T>(IO<T> work)
        => IO.liftVAsync(environment => s_commandGate.Value.ExecuteAsync(() => work.Bracket().RunAsync(environment), environment.Token)).OnMainThread;

    internal static Fin<T> Joined<T>(IO<T> work) => work.Blocking.RunSafe();

    private static Task<Fin<T>> RanAsync<T>(IO<T> work, CancellationToken token) => IO.liftVAsync(() => work.RunAsync(token)).RunSafeAsync().AsTask();
    private static Task<Fin<T>> RanAsync<T>(IO<T> work, EnvIO scope) => IO.liftVAsync(() => work.RunAsync(scope)).RunSafeAsync().AsTask();

    // --- [THREADS]

    extension<T>(IO<T> work) {
        public IO<T> OnMainThread => IO.liftVAsync(environment => RhinoApp.IsOnMainThread switch {
            true => work.RunAsync(environment),
            false when Application.Instance is null && RhinoApp.IsRunningHeadless => HeadlessAsync(work, environment),
            false => SwitchedAsync(work, environment),
        });

        public IO<T> OffMainThread => IO.liftVAsync(environment => RhinoApp.IsOnMainThread switch {
            true => new ValueTask<T>(Task.Run(() => work.RunAsync(environment).AsTask(), environment.Token)),
            false => work.RunAsync(environment),
        });

        public IO<T> Scoped(Option<EnvIO> scope = default) => IO.liftVAsync(environment => work.RunAsync((scope || ResolvePrimary().Map(static bound => bound.Scope)).IfNone(environment)));

        public IO<T> Blocking
            => IO.lift(environment => {
                int prior = s_blockingDepth.Value;
                s_blockingDepth.Value = prior + 1;
                try {
                    return s_threading.IsValueCreated || (HostUtils.RunningInRhino && RhinoApp.IsOnMainThread)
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

    internal static IO<JoinableTaskContext> Threading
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

    private static async ValueTask<T> SwitchedAsync<T>(IO<T> work, EnvIO environment) {
        JoinableTaskContext threading = await Threading.RunAsync(environment).ConfigureAwait(false);
        await threading.Factory.SwitchToMainThreadAsync(environment.Token);
        return await work.RunAsync(environment).ConfigureAwait(false);
    }
}
