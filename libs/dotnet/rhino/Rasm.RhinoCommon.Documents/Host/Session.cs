using System.Diagnostics;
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

    private sealed record Bound(Either<Skin, PlugIn> Host, Assembly Assembly, ActivitySource Activities, ILogger Logger, EnvIO Scope, JoinableTaskCollection Pending, Fin<NativeSession> Native) {
        public JoinableTaskFactory Starting { get; } = Pending.Context.CreateFactory(Pending);
    }

    private sealed record MainThread(JoinableTaskContext Context);

    private static readonly Lazy<MainThread> s_threading = new(static () => new MainThread(new JoinableTaskContext()));
    private static readonly Atom<(Option<Bound> Current, Option<Bound> Closing)> s_state = Atom((Current: Option<Bound>.None, Closing: Option<Bound>.None));

    private static IO<JoinableTaskContext> Threading
        => IO.liftVAsync(static async environment => s_threading.IsValueCreated || RhinoApp.IsOnMainThread
            ? s_threading.Value.Context
            : await Application.Instance.InvokeAsync(static () => s_threading.Value.Context).WaitAsync(environment.Token).ConfigureAwait(false));

    private static Fin<Bound> Current => s_state.Value.Current.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(Session)));

    public static Fin<PlugIn> PlugIn
        => Current.Bind(static bound => bound.Host.Match(Left: static skin => Fin.Fail<PlugIn>(Fault.Of(RhinoReason.Mismatched, skin.GetType())), Right: static plugIn => plugIn));

    public static Fin<Assembly> Assembly => Current.Map(static bound => bound.Assembly);

    public static Fin<ActivitySource> Activities => Current.Map(static bound => bound.Activities);

    public static Fin<ILogger> Logger => Current.Map(static bound => bound.Logger);

    internal static Fin<NativeSession> Native => Current.Bind(static bound => bound.Native);

    // --- [LIFECYCLE]

    public static IO<Unit> Bind(Either<Skin, PlugIn> host, Assembly assembly, ILogger log)
        => from threading in Threading
           from name in IO.lift(Conversions.Required(assembly.GetName().Name))
           from native in IO.lift<Fin<NativeSession>>(() => Conversions.Identified(host.Match(Left: static skin => skin.GetType(), Right: static plugIn => plugIn.GetType()).Assembly)
               .Bind(NativeSession.Open)).OnMainThread
           from fresh in IO.lift(() => new Bound(
               host, assembly, new ActivitySource(name, assembly.GetName().Version?.ToString()), log, EnvIO.New(token: CancellationToken.None), threading.CreateCollection(), native))
           from state in s_state.SwapIO(state => state.Current.IsSome ? state : (fresh, None))
           from taken in unless(state.Current.Exists(bound => ReferenceEquals(bound, fresh)), Release(fresh) >> IO.fail<Unit>(Fault.Of(RhinoReason.Taken, assembly))).As()
           select unit;

    public static IO<Unit> Close
        => (from state in s_state.SwapIO(static state => (None, state.Current))
            from closed in state.Closing.Traverse(Release).As()
            select unit).Uninterruptible();

    private static IO<Unit> Release(Bound bound)
        => (Products.Each(Seq(
                IO.liftAsync(() => bound.Scope.Source.CancelAsync().ToUnit()),
                IO.liftAsync(() => bound.Pending.JoinTillEmptyAsync(CancellationToken.None).ToUnit()),
                IO.lift(bound.Scope.DisposeResources),
                bound.Native.Traverse(static native => IO.lift(native.Dispose).OnMainThread).As().Map(unit),
                IO.lift(bound.Scope.DisposeNonResources),
                IO.lift(bound.Activities.Dispose))).Map(unit)
            | @catch(error => IO.lift(() => bound.Logger.Failed(error, nameof(Close))) >> IO.fail<Unit>(error)))
        .Ensuring(IO.lift(() => Optional(bound.Logger as IDisposable).Iter(static held => held.Dispose())))
        .Uninterruptible();

    // --- [EXECUTION]

    public static Fin<T> Run<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => s_state.Value.Current.Match(Some: bound => Joined(Traced(bound, operation, link, Reported(bound, operation, work))), None: () => Joined(work));

    public static Task<Fin<T>> StartAsync<T>(IO<T> work, [CallerArgumentExpression(nameof(work))] string operation = "", Option<TraceLink> link = default)
        => s_state.Value.Current.Match(
            Some: bound => bound.Starting.RunAsync(() => RanAsync(
                Traced(bound, operation, link, bound.Scope.Token.IsCancellationRequested ? work : Reported(bound, operation, work)), bound.Scope.Token)).Task,
            None: () => Task.Run(() => RanAsync(work, CancellationToken.None)));

    public static Unit Failed(Error error, [CallerMemberName] string operation = "") => s_state.Value.Current.Iter(bound => bound.Logger.Failed(error, operation));

    public static IO<T> Waited<T>(Func<CancellationToken, Task<T>> wait, [CallerMemberName] string operation = "")
        => from threading in Threading
           from free in IO.lift(() => Fault.Unless(!threading.IsMainThreadBlocked(), RhinoReason.Unavailable, operation))
           from value in IO.liftAsync(environment => wait(environment.Token))
           select value;

    public static IO<Task<Fin<T>>> Detached<T>(IO<T> work)
        => from threading in Threading
           from environment in IO.env
           select Task.Run(async () => {
               using JoinableTaskContext.RevertRelevance relevance = threading.SuppressRelevance();
               return await RanAsync(work, environment.Token).ConfigureAwait(false);
           }, environment.Token);

    internal static Fin<T> Joined<T>(IO<T> work) => Threading.RunSafe().Bind(threading => threading.Factory.Run(() => RanAsync(work, CancellationToken.None)));

    private static Task<Fin<T>> RanAsync<T>(IO<T> work, CancellationToken token) => IO.liftVAsync(() => work.RunAsync(token)).RunSafeAsync().AsTask();

    private static IO<T> Traced<T>(Bound bound, string operation, Option<TraceLink> link, IO<T> work)
        => link.Map(traced => bound.Activities.Span(operation, work, traced.Kind, traced.Parent)).IfNone(() => bound.Activities.Span(operation, work));

    private static IO<T> Reported<T>(Bound bound, string operation, IO<T> work)
        => work | @catch(error => IO.lift(() => bound.Logger.Failed(error, operation)) >> IO.fail<T>(error));

    // --- [THREADS]

    extension<T>(IO<T> work) {
        public IO<T> OnMainThread
            => IO.liftVAsync(environment => s_threading.IsValueCreated && s_threading.Value.Context.IsOnMainThread ? work.RunAsync(environment) : SwitchedAsync(work, environment));

        public IO<T> Scoped(Option<EnvIO> scope = default)
            => IO.liftVAsync(environment => work.RunAsync((scope || s_state.Value.Current.Map(static bound => bound.Scope)).IfNone(environment)));

        internal IO<T> Blocking
            => IO.lift(environment => s_threading.IsValueCreated ? s_threading.Value.Context.Factory.Run(() => work.RunAsync(environment).AsTask()) : work.Run(environment));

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
