using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.Display;
using Rhino.UI;

namespace Rasm.RhinoCommon.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CameraMove(ViewportSet Viewports, CameraPose To, NodaTime.Duration Span, Func<double, double> Progress, RedrawPolicy Redraw) {

    // --- [SOURCES]

    internal Reduced<double> Sample(NodaTime.Duration elapsed)
        => elapsed < Span ? Reduced.Continue(Progress(elapsed / Span)) : Reduced.Done(Progress(1d));

    // --- [DRIVING]

    public IO<MotionHandle> Drive(RhinoDoc document, Func<Sink<NodaTime.Duration>, IO<Unit>>? frames = null)
        => from rows in Viewport.Viewports.Resolve(document, Viewports)
           from motions in rows.TraverseM(row => Cameras.Read(row.Viewport).Map(pose => new ViewportMotion(row, pose, pose.Toward(To)))).As()
           from pushed in IO.lift(() => rows.Filter(static row => row.Pending.IsNone).Iter(static row => row.Viewport.PushViewProjection()))
           from ticks in use(IO.lift(static () => Conduit.make(Buffer<NodaTime.Duration>.New)), static open => open.Complete())
           from motion in use(IO.lift(() => new Motion(
               document, this, frames ?? (sink => ScreenFrames(document, sink)), ticks,
               Ref(new MotionState(motions, NodaTime.Duration.Zero, NodaTime.Duration.Zero, None, new Phase.Paused())))), static state => state.Halt())
           from consumer in use(
               motion.Ticks.Reduce(unit, (_, tick) => motion.Frame(tick)).Finally(motion.Halt()).Fork(),
               static fork => fork.Cancel)
           let handle = new MotionHandle(motion, consumer)
           from resumed in handle.Resume()
           select handle;

    private static IO<Unit> ScreenFrames(RhinoDoc document, Sink<NodaTime.Duration> sink)
        => (from window in IO.lift(() => Conversions.Required(RhinoEtoApp.MainWindowForDocument(document)))
            from linked in IHostPlatform.Current.FrameLink(window, tick => Session.Run(sink.Post(tick).Map(static _ => true), failed: false))
            from started in linked(true)
            select unit).OnUiThread();
}

internal sealed record ViewportMotion(ViewportRef Row, CameraPose Opening, Func<double, Fin<CameraPose>> Path) {
    public CameraPose Shown { get; init; } = Opening;
    public uint Written { get; init; } = Row.Viewport.ChangeCounter;
}

[RegularUnion]
internal abstract partial record Phase {
    internal sealed record Running(EnvIO Source) : Phase;

    internal sealed record Paused : Phase;

    internal sealed record Stopped : Phase;
}

internal sealed record MotionState(Seq<ViewportMotion> Viewports, NodaTime.Duration Start, NodaTime.Duration Clock, Option<NodaTime.Duration> Last, Phase Phase);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record Motion(RhinoDoc Document, CameraMove Move, Func<Sink<NodaTime.Duration>, IO<Unit>> Frames, Conduit<NodaTime.Duration, NodaTime.Duration> Ticks, Ref<MotionState> State) {
    public IO<(MotionState Prior, MotionState Next)> Transition(Func<MotionState, MotionState> next)
        => atomicIO(() => (Prior: State.Value, Next: swap(State, next)));

    public IO<Unit> Halt()
        => Transition(static state => state with { Phase = new Phase.Stopped() }).Bind(moved => moved.Prior.Phase.Switch(
            (Motion: this, moved.Next),
            running: static (state, running) => Products.Each(Seq(IO.lift(running.Source.Dispose), state.Motion.Finished(state.Next))).Map(unit),
            paused: static (state, _) => state.Motion.Finished(state.Next),
            stopped: static (_, _) => IO.pure(unit))).OnUiThread().Uninterruptible();

    public IO<T> Uncommitted<T>(IO<T> body)
        => Products.Changed(() => Document.UndoRecordingEnabled, value => Document.UndoRecordingEnabled = value, value: false).Bind(_ => body).Bracket();

    private IO<Unit> Finished(MotionState state) {
        Seq<ViewportMotion> details = state.Viewports.Filter(static motion => motion.Row.Pending.IsSome);
        return Products.Each(Seq(
            Ticks.Complete(),
            when(!details.IsEmpty,
                Uncommitted(Products.Each(details.Map(static motion => Written(motion.Row, motion.Opening)))).Map(static _ => unit)
                >> Commits.Commit(Document, nameof(CameraMove), Move.Redraw, Products.Each(details.Map(static motion => Written(motion.Row, motion.Shown)))).Map(unit)).As()))
            .Map(unit);
    }

    internal static IO<Unit> Written(ViewportRef row, CameraPose pose)
        => IO.lift(() => Cameras.Write(row.Viewport, pose)) >> row.Commit;

    internal IO<Reduced<Unit>> Frame(NodaTime.Duration tick)
        => Transition(held => held.Phase is Phase.Running
             ? held with { Clock = held.Last.Match(Some: last => held.Clock + (tick - last), None: () => held.Clock), Last = tick }
             : held).Bind(moved => moved.Next.Phase.Switch(
             (Motion: this, State: moved.Next),
             running: static (state, _) => state.Motion.Show(state.State, state.Motion.Move.Sample(state.State.Clock - state.State.Start)),
             paused: static (_, _) => Reduced.ContinueIO(unit),
             stopped: static (_, _) => Reduced.DoneIO(unit)))
        .OnUiThread();

    private IO<Reduced<Unit>> Show(MotionState state, Reduced<double> sample)
        => from shown in Commits.WithinRedraw(Document, Move.Redraw, Uncommitted(
            state.Viewports.Filter(static leg => leg.Row.Viewport.ChangeCounter == leg.Written).TraverseM(leg =>
                from pose in IO.lift(() => leg.Path(sample.Value))
                from written in Written(leg.Row, pose)
                select leg with { Shown = pose, Written = leg.Row.Viewport.ChangeCounter }).As()))
           from updated in Transition(held => held with {
               Viewports = held.Viewports.Choose(leg => shown.Find(moved => ReferenceEquals(moved.Row, leg.Row)).Map(moved => moved with { Path = leg.Path })).Strict(),
           })
           select sample.Continue || updated.Next.Start != state.Start ? Reduced.Continue(unit) : Reduced.Done(unit);
}

public sealed class MotionHandle {
    private readonly Motion _motion;

    internal MotionHandle(Motion motion, ForkIO<Unit> consumer) => (_motion, Completed) = (motion, consumer.Await);

    public IO<Unit> Completed { get; }

    public IO<Unit> Pause()
        => _motion.Transition(static state => state.Phase is Phase.Running ? state with { Phase = new Phase.Paused(), Last = None } : state)
            .Bind(static moved => IO.lift(() => (moved.Prior.Phase as Phase.Running)?.Source.Dispose())).OnUiThread().Uninterruptible();

    public IO<Unit> Resume()
        => from scope in IO.lift(static () => EnvIO.New(token: CancellationToken.None))
           from moved in _motion.Transition(state => state.Phase is Phase.Paused ? state with { Phase = new Phase.Running(scope), Last = None } : state)
           from started in moved.Prior.Phase.Switch(
               (Motion: _motion, Scope: scope, moved.Next.Viewports),
               running: static (state, _) => IO.lift(state.Scope.Dispose),
               paused: static (state, _) => (state.Viewports.TraverseM(static leg => use(() => new RhinoViewDynamicChange(leg.Row.View))).As().Map(unit).OnUiThread()
                       >> state.Motion.Frames(state.Motion.Ticks.Sink)).As().Scoped(state.Scope)
                   .Catch(error => state.Motion.Halt() >> IO.fail<Unit>(error)).As(),
               stopped: static (state, _) => IO.lift(state.Scope.Dispose) >> IO.fail<Unit>(Errors.Cancelled))
           select unit;

    public IO<Unit> Retarget(CameraPose goal)
        => _motion.Transition(state => state.Phase is Phase.Stopped
                ? state
                : state with { Start = state.Clock, Viewports = state.Viewports.Map(leg => leg with { Path = leg.Shown.Toward(goal) }).Strict() })
            .Bind(static moved => when(moved.Prior.Phase is Phase.Stopped, IO.fail<Unit>(Errors.Cancelled)).As());

    public IO<Unit> Stop() => _motion.Halt();
}
