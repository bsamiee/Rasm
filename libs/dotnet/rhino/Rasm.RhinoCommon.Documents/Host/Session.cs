using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Diagnostics.Tracing;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Eto.Forms;
using Foundation;
using Microsoft.VisualStudio.Threading;
using Rasm.ClangSharp;
using Rasm.Editing;
using Rasm.Traversals;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;
using Rhino.UI;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TraceLink(ActivityContext Parent, ActivityKind Kind = ActivityKind.Internal);

internal readonly record struct ForkHandle<T>(IO<T> Await, IO<T> Join);

public sealed class HostSession {
    internal SessionRegistration Registration { get; }

    internal EnvIO Scope { get; }

    internal JoinableTaskCollection Pending { get; }

    internal Ref<Option<Seq<IO<Unit>>>> Finalizers { get; } = Ref(Some(Seq<IO<Unit>>()));

    internal JoinableTaskFactory Starting { get; }

    internal IDisposable HangNotifications { get; }

    internal Fin<NativeResource> Native { get; }

    public Option<Either<Skin, PlugIn>> Host { get; }

    public Assembly Assembly { get; }

    internal CultureInfo Language => field ??= Session.Spoken(Assembly);

    public ActivitySource Activities { get; }

    public ILogger Logger { get; }

    public Fin<Guid> Product { get; }

    internal HostSession(
        SessionRegistration slot, Option<Either<Skin, PlugIn>> host, Assembly assembly, ActivitySource activities, ILogger logger,
        EnvIO scope, JoinableTaskCollection pending, IDisposable hangNotifications, Fin<Guid> product, Fin<NativeResource> native) {
        Registration = slot;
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

    internal Fin<PersistentSettings> Settings
        => Host.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(PersistentSettings)))
            .Bind(static host => host.Match(
                Left: static skin => Conversions.Required(skin.Settings),
                Right: static plugIn => Conversions.Required(plugIn.Settings)));

    public Fin<PlugIn> PlugIn
        => Host.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(PlugIn)))
            .Bind(static host => host.Match<Fin<PlugIn>>(Left: static skin => Fault.Of(RhinoReason.Mismatched, skin.GetType()), Right: static plugIn => plugIn));

    public bool IsLive => Registration.IsLive;

    public IO<Unit> Close => Session.Release(this);

    public Fin<Unit> Shutdown() => Session.Joined(Close);

    public Fin<T> Shutdown<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "")
        => (Run(work, operation), Shutdown()).Apply(static (result, _) => result).As();

    public IO<T> Attached<T>(IO<T> body) => body.Scoped(Some(Scope));

    public Fin<T> Run<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => Session.RunIn(this, work, operation, link);

    public Task<Fin<T>> StartAsync<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => Session.StartInAsync(this, work, operation, link);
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
        internal sealed record Closing(Lazy<JoinableTask<Fin<Unit>>> Completion) : Lifecycle;
        internal sealed record Closed : Lifecycle;
    }

    private static readonly Lifecycle s_closed = new Lifecycle.Closed();
    private Lifecycle _state = new Lifecycle.Opening(Cancelled: false);
    private int _enqueuing;
    private readonly AsyncManualResetEvent _drained = new(initialState: true);

    internal Assembly Assembly { get; } = assembly;

    internal Fin<Guid> Product { get; } = product;

    internal bool IsSkin => host.Exists(static registered => registered.IsLeft);

    internal (bool Unbound, bool Skin) Priority => (host.IsNone, IsSkin);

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

    internal Option<Lazy<JoinableTask<Fin<Unit>>>> BeginClosing(Func<SessionRegistration, HostSession, JoinableTask<Fin<Unit>>> start) {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Session {
    private sealed class ActiveRun(SessionRegistration slot, ActiveRun? parent) {
        private volatile bool _completed;

        internal bool Contains(SessionRegistration target) => (!_completed && ReferenceEquals(slot, target)) || parent?.Contains(target) is true;

        internal void Complete() => _completed = true;
    }

    private static readonly Lazy<JoinableTaskContext> s_threading = new(static () => new JoinableTaskContext());
    private static readonly Lock s_gate = new();
    private static readonly List<SessionRegistration> s_registrations = [];
    private static readonly System.Threading.AsyncLocal<HostSession?> s_ambient = new();
    private static readonly System.Threading.AsyncLocal<ActiveRun?> s_active = new();
    private static readonly ThreadLocal<int> s_blockingDepth = new(static () => 0);
    private static readonly AsyncSemaphore s_headlessGate = new(1);
    private static readonly System.Threading.AsyncLocal<TaskCompletionSource?> s_headlessTurn = new();

    // --- [LANGUAGE]

    [Description("The language a plug-in speaks with a person. It is Rhino's, or the one their machine is set to where Rhino lacks that language and the plug-in brings it")]
    public static CultureInfo Language => Current.Map(static bound => bound.Language).IfFail(static _ => OfRhino);

    private static CultureInfo OfRhino => Try.lift(static () => CultureInfo.GetCultureInfo(Localization.CurrentLanguageId)).Run().IfFail(static _ => CultureInfo.CurrentUICulture);

    internal static CultureInfo Spoken(Assembly plugIn)
        => Try.lift(static () => OperatingSystem.IsMacOS() ? OfMac() : CultureInfo.CurrentUICulture).Run().ToOption()
            .Filter(machine => Messages.Languages(plugIn).Exists(held => SharesLanguage(held, machine)) && HostUtils.RunningInRhino && Lacks(machine))
            .IfNone(static () => OfRhino);

    [SupportedOSPlatform("macos")]
    private static CultureInfo OfMac() => CultureInfo.GetCultureInfo(NSLocale.PreferredLanguages[0]);

    private static bool Lacks(CultureInfo machine) {
        bool listed = Localization.GetLanguages(out SimpleArrayInt ids, out ClassArrayString names);
        using (ids)
        using (names)
            return listed && !toSeq(ids.ToArray()).Exists(id => SharesLanguage(CultureInfo.GetCultureInfo(id), machine));
    }

    private static bool SharesLanguage(CultureInfo first, CultureInfo second) => string.Equals(first.TwoLetterISOLanguageName, second.TwoLetterISOLanguageName, StringComparison.Ordinal);

    // --- [ACCESS]

    private static Option<HostSession> ResolvePrimary() {
        lock (s_gate) return s_ambient.Value is { } bound && IsExecuting(bound.Registration) ? Some(bound) : LiveLocked(Optional(s_ambient.Value));
    }

    private static Option<HostSession> LiveLocked(Option<HostSession> ambient)
        => ambient.Match(
            Some: static session => Conversions.Present(session.Registration.IsLive, session),
            None: static () => Optional(s_registrations.Where(static slot => slot.IsLive).MinBy(static slot => slot.Priority)?.LiveSession));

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

    public static IO<T> With<T>(Option<HostSession> owner, IO<T> work)
        => owner.Match(
            Some: session => IO.liftVAsync(async environment => {
                HostSession? prior = s_ambient.Value;
                s_ambient.Value = session;
                try {
                    return await work.RunAsync(environment).ConfigureAwait(false);
                } finally {
                    s_ambient.Value = prior;
                }
            }),
            None: () => work);

    public static IO<HostSession> Open(Either<Skin, PlugIn> host, Assembly assembly, ILogger log)
        => OpenCore(
            Some(host),
            Conversions.Identified(host.Match(Left: static skin => skin.GetType(), Right: static plugIn => plugIn.GetType()).Assembly),
            assembly,
            log);

    public static IO<HostSession> Open(Guid product, Assembly assembly, ILogger log)
        => IO.lift(Fault.Unless(product != Guid.Empty, RhinoReason.Invalid, product)).Bind(_ => OpenCore(None, product, assembly, log));

    public static IO<Unit> Bind(Either<Skin, PlugIn> host, Assembly assembly, ILogger log) => Open(host, assembly, log).Map(unit);

    public static IO<T> Use<T>(Guid product, Assembly assembly, ILogger log, IO<T> work)
        => Scopes.Acquired(Open(product, assembly, log), Release).Bind(session => With(session, work)).Bracket();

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
                let created = new HostSession(slot, host, assembly, activities, log, scope, threading.CreateCollection(), hangNotifications, product, native)
                from published in IO.lift(() => Published(slot, created))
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

        Fin<HostSession> Published(SessionRegistration slot, HostSession created) {
            lock (s_gate) return slot.TryPublish(created) ? created : ignore(s_registrations.Remove(slot)).Return(Fault.Of(RhinoReason.Unavailable, assembly));
        }
    }

    public static IO<Unit> Close
        => IO.lift(static () => s_ambient.Value)
            .Bind(static ambient => ambient is not null ? Release(ambient) : CloseRegistered(static _ => true)).Uninterrupted;

    public static IO<Unit> Release(HostSession session) => CloseRegistered(slot => ReferenceEquals(session.Registration, slot));

    public static IO<Unit> Release(Assembly assembly) => CloseRegistered(slot => ReferenceEquals(slot.Assembly, assembly));

    public static IO<Unit> AfterWork(IO<Unit> release)
        => IO.lift(static () => Current).Bind(bound => bound.Finalizers.Exchange(pending => pending.Map(items => release.Cons(items)))
            .Bind(static pending => IO.lift(pending.ToFin(Errors.Closed)).Map(unit)));

    private static IO<Unit> CloseRegistered(Func<SessionRegistration, bool> matches) {
        return IO.lift(Closing).Bind(tasks => Calls.Each(tasks.Map(Complete)).Map(unit)).Uninterrupted;

        Seq<(SessionRegistration Registration, Lazy<JoinableTask<Fin<Unit>>> Task)> Closing() {
            lock (s_gate) return toSeq(s_registrations).Filter(matches).Choose(static slot =>
                slot.BeginClosing(StartReleaseAsync).Map(task => (slot, task))).Strict();
        }

        static IO<Unit> Complete((SessionRegistration Registration, Lazy<JoinableTask<Fin<Unit>>> Task) closing)
            => IO.lift(() => closing.Task.Value).Bind(task => IsExecuting(closing.Registration)
                ? unitIO
                : IO.liftAsync(() => task.JoinAsync(CancellationToken.None)).Bind(static outcome => IO.lift(outcome)));
    }

    private static JoinableTask<Fin<Unit>> StartReleaseAsync(SessionRegistration slot, HostSession session)
        => session.Pending.Context.Factory.RunAsync(() => RanAsync(
            ReleaseCore(slot, session).Ensuring(IO.lift(() => {
                lock (s_gate) {
                    s_registrations.Remove(slot);
                    slot.MarkClosed();
                }
            })), CancellationToken.None));

    private static IO<Unit> ReleaseCore(SessionRegistration slot, HostSession bound)
        => (Calls.Each(Seq(
                IO.liftAsync(() => bound.Scope.Source.CancelAsync().ToUnit()),
                IO.liftAsync(() => slot.WaitForEnqueuingAsync().ToUnit()),
                IO.liftAsync(() => bound.Pending.JoinTillEmptyAsync(CancellationToken.None).ToUnit()),
                bound.Finalizers.Exchange(static _ => None).Bind(static releases => Calls.Each(releases.IfNone([])).Map(unit)),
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
        => RunIn(None, work, operation, link);

    public static Fin<T> RunIn<T>(
        Option<HostSession> owner, IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default) {
        return Joined(IO.lift(() => Reserve(operation, owner)).Bind(held => held.Map(Tracked).IfNone(work)));

        IO<T> Tracked(HostSession bound)
            => IO.liftAsync(environment => EnqueueAsync(bound, () => RanAsync(Owned(bound, work, operation, link), environment), defer: false)
                    .JoinAsync(CancellationToken.None))
                .Bind(static outcome => IO.lift(outcome));
    }

    private static Fin<Option<HostSession>> Reserve(string operation, Option<HostSession> requested = default) {
        lock (s_gate) {
            Option<HostSession> ambient = requested || Optional(s_ambient.Value);
            return LiveLocked(ambient).Match(
                Some: bound => bound.Registration.BeginStart().ToFin(Fault.Of(RhinoReason.Unavailable, operation)).Map(Some),
                None: () => ambient.IsSome || s_registrations.Exists(static slot => slot.IsClosingOrOpening)
                    ? Fault.Of(RhinoReason.Unavailable, operation) : Option<HostSession>.None);
        }
    }

    public static Task<Fin<T>> StartAsync<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => StartInAsync(None, work, operation, link);

    public static Task<Fin<T>> StartInAsync<T>(
        Option<HostSession> owner, IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => Reserve(operation, owner).Match(
            Succ: held => held.Match(
                Some: bound => StartedAsync(bound, work, operation, link).Task,
                None: () => Task.Run(() => RanAsync(work, CancellationToken.None))),
            Fail: static error => Task.FromResult<Fin<T>>(error));

    private static JoinableTask<Fin<T>> StartedAsync<T>(HostSession bound, IO<T> work, string operation, Option<TraceLink> link)
        => EnqueueAsync(bound, () => RanAsync(Owned(bound, work, operation, link), bound.Scope.Token));

    private static JoinableTask<Fin<T>> EnqueueAsync<T>(HostSession owner, Func<Task<Fin<T>>> run, bool defer = true) {
        try {
            return owner.Starting.RunAsync(defer ? DeferredAsync : run);
        } finally {
            lock (s_gate) owner.Registration.EndStart();
        }

        async Task<Fin<T>> DeferredAsync() {
            await Task.Yield().ConfigureAwait(false);
            return await run().ConfigureAwait(false);
        }
    }

    private static bool IsExecuting(SessionRegistration slot) => s_active.Value?.Contains(slot) is true;

    private static IO<T> Owned<T>(HostSession owner, IO<T> work, string operation, Option<TraceLink> link)
        => Tracking(owner, Traced(owner, operation, link, Reported(owner, operation, work)));

    private static IO<T> Tracking<T>(HostSession owner, IO<T> work)
        => IO.liftVAsync(async environment => {
            ActiveRun? previous = s_active.Value;
            ActiveRun current = new(owner.Registration, previous);
            s_active.Value = current;
            try {
                return await With(owner, work).RunAsync(environment).ConfigureAwait(false);
            } finally {
                current.Complete();
                s_active.Value = previous;
            }
        });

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
        return Reserve(nameof(Detached)).Match(
            Succ: held => held.Match(
                Some: owner => EnqueueAsync(owner, () => RunLinkedAsync(owner)).Task,
                None: () => Task.Run(() => RunCoreAsync(work, token), CancellationToken.None)),
            Fail: static error => Task.FromResult<Fin<T>>(error));

        async Task<Fin<T>> RunLinkedAsync(HostSession owner) {
            using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(token, owner.Scope.Token);
            return await RunCoreAsync(Tracking(owner, work), linked.Token).ConfigureAwait(false);
        }

        static async Task<Fin<T>> RunCoreAsync(IO<T> body, CancellationToken effective) {
            try {
                using JoinableTaskContext.RevertRelevance relevance = s_threading.IsValueCreated ? s_threading.Value.SuppressRelevance() : default;
                return await RanAsync(body, effective).ConfigureAwait(false);
            } catch (OperationCanceledException) {
                return Fin.Fail<T>(Errors.Cancelled);
            }
        }
    }

    public static IO<Unit> StartJoined(IO<Unit> work, IO<Unit> previous, [CallerArgumentExpression(nameof(work))] string operation = "") {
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

    internal static IO<ForkHandle<T>> StartFork<T>(IO<T> body, EnvIO scope) {
        return IO.lift(() => Reserve(nameof(StartFork)).Map(held => held.Match(
            Some: owner => Forked(EnqueueAsync(owner, () => RunOwnedAsync(owner)).JoinAsync),
            None: () => s_threading.IsValueCreated
                ? Forked(s_threading.Value.Factory.RunAsync(DeferredAsync).JoinAsync)
                : Forked(Task.Run(() => RanAsync(body, scope)).WaitAsync))));

        async Task<Fin<T>> RunOwnedAsync(HostSession owner) {
            await using ConfiguredAsyncDisposable stopping = owner.Scope.Token.Register(scope.Source.Cancel).ConfigureAwait(false);
            return await RanAsync(Tracking(owner, body), scope).ConfigureAwait(false);
        }

        async Task<Fin<T>> DeferredAsync() {
            await Task.Yield().ConfigureAwait(false);
            return await RanAsync(body, scope).ConfigureAwait(false);
        }
    }

    private static ForkHandle<T> Forked<T>(Func<CancellationToken, Task<Fin<T>>> wait)
        => new(IO.liftAsync(env => wait(env.Token)).Bind(static outcome => IO.lift(outcome)),
            IO.liftAsync(() => wait(CancellationToken.None)).Bind(static outcome => IO.lift(outcome)));

    private static ValueTask<T> HeadlessAsync<T>(IO<T> work, EnvIO environment) {
        return s_headlessTurn.Value is { Task.IsCompleted: false } ? work.RunAsync(environment) : EnteredAsync();

        async ValueTask<T> EnteredAsync() {
            using AsyncSemaphore.Releaser held = await s_headlessGate.EnterAsync(environment.Token).ConfigureAwait(false);
            TaskCompletionSource turn = new(TaskCreationOptions.RunContinuationsAsynchronously);
            s_headlessTurn.Value = turn;
            try {
                return await work.RunAsync(environment).ConfigureAwait(false);
            } finally {
                turn.SetResult();
            }
        }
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

        public IO<T> OffMainThread => IO.liftVAsync(environment => RhinoApp.IsOnMainThread switch {
            true => new ValueTask<T>(Task.Run(() => work.RunAsync(environment).AsTask(), environment.Token)),
            false => work.RunAsync(environment),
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
