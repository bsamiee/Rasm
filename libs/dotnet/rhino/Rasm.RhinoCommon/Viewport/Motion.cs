using Eto.Forms;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.UI;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.UI;

namespace Rasm.RhinoCommon.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CameraMove(ViewportSet Viewports, CameraPose To, NodaTime.Duration Span, Func<double, double> Progress, RedrawPolicy Redraw) {

    public IO<MotionHandle> Drive(RhinoDoc document, Func<Func<NodaTime.Duration, bool>, IO<Unit>>? frames = null)
        => from rows in Viewport.Viewports.Resolve(document, Viewports)
           from motions in rows.MapM(static row => Cameras.Read(row.Viewport).Map(pose => (Row: row, Opening: pose)))
           from pushed in IO.lift(() => rows.Filter(static row => row.Pending.IsNone).Iter(static row => row.Viewport.PushViewProjection()))
           from handle in use(
               IO.lift(() => new MotionHandle(document, this, frames ?? (tick => ScreenFrames(document, tick)), motions.Map(held => new ViewportMotion(held.Row, held.Opening, held.Opening.Toward(To))).Strict())),
               static motion => motion.Stop())
           from resumed in handle.Resume()
           select handle;

    private static IO<Unit> ScreenFrames(RhinoDoc document, Func<NodaTime.Duration, bool> tick)
        => (from window in IO.lift(() => Conversions.Required(RhinoEtoApp.MainWindowForDocument(document)))
            from linked in IHostPlatform.Current.FrameLink(window, tick)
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

public sealed class MotionHandle {

    // --- [STATE]

    private readonly RhinoDoc _document;
    private readonly CameraMove _move;
    private readonly Func<Func<NodaTime.Duration, bool>, IO<Unit>> _frames;
    private readonly TaskCompletionSource<Fin<Unit>> _ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private MotionState _state;

    internal MotionHandle(RhinoDoc document, CameraMove move, Func<Func<NodaTime.Duration, bool>, IO<Unit>> frames, Seq<ViewportMotion> viewports)
        => (_document, _move, _frames, _state) = (document, move, frames, new MotionState(viewports, NodaTime.Duration.Zero, NodaTime.Duration.Zero, None, new Phase.Paused()));

    public IO<Unit> Completed => Session.Waited(_ended.Task.WaitAsync).Bind(static ended => IO.lift(ended));

    private IO<(MotionState Prior, MotionState Next)> Transition(Func<MotionState, MotionState> next)
        => IO.lift(() => {
            MotionState prior = _state;
            _state = next(prior);
            return (Prior: prior, Next: _state);
        }).OnUiThread();

    // --- [CONTROL]

    public IO<Unit> Pause()
        => Transition(static state => state.Phase is Phase.Running ? state with { Phase = new Phase.Paused(), Last = None } : state)
            .Bind(static moved => Released(moved.Prior.Phase)).Uninterruptible();

    public IO<Unit> Resume()
        => from scope in IO.lift(static () => EnvIO.New(token: CancellationToken.None))
           from moved in Transition(state => state.Phase is Phase.Paused ? state with { Phase = new Phase.Running(scope), Last = None } : state)
           from started in moved.Prior.Phase.Switch(
               (Motion: this, Scope: scope, moved.Next.Viewports),
               running: static (held, _) => IO.lift(held.Scope.Dispose),
               paused: static (held, _) => held.Motion.Framed(held.Viewports).Scoped(held.Scope) | @catch(error => held.Motion.Halt(error) >> IO.fail<Unit>(error)),
               stopped: static (held, _) => IO.lift(held.Scope.Dispose) >> IO.fail<Unit>(Errors.Cancelled))
           select unit;

    private IO<Unit> Framed(Seq<ViewportMotion> viewports)
        => from held in viewports.MapM(static leg => use(() => new RhinoViewDynamicChange(leg.Row.View))).OnUiThread()
           from linked in _frames(Tick)
           select unit;

    public IO<Unit> Retarget(CameraPose goal)
        => Transition(state => state.Phase is Phase.Stopped
                ? state
                : state with { Start = state.Clock, Viewports = state.Viewports.Map(leg => leg with { Path = leg.Shown.Toward(goal) }).Strict() })
            .Bind(static moved => when(moved.Prior.Phase is Phase.Stopped, IO.fail<Unit>(Errors.Cancelled)).As());

    public IO<Unit> Stop() => Halt(unit);

    // --- [FRAMES]

    private bool Tick(NodaTime.Duration now)
        => Session.Run(
            Transition(held => held.Phase is Phase.Running
                    ? held with { Clock = held.Clock + held.Last.Map(last => now - last).IfNone(NodaTime.Duration.Zero), Last = now }
                    : held)
                .Bind(moved => moved.Next.Phase is Phase.Running ? Shown(moved.Next) : IO.pure(value: false))
                .Catch(error => Halt(error) >> IO.fail<bool>(error)).As(),
            failed: false, nameof(CameraMove));

    private IO<bool> Shown(MotionState state) {
        NodaTime.Duration elapsed = state.Clock - state.Start;
        return from shown in Commits.WithinRedraw(_document, _move.Redraw, Unrecorded(state.Viewports, state.Viewports
                .Filter(static leg => leg.Row.Viewport.ChangeCounter == leg.Written)
                .MapM(leg =>
                    from pose in IO.lift(leg.Path(_move.Progress(elapsed < _move.Span ? elapsed / _move.Span : 1d)))
                    from written in Written(leg.Row, pose)
                    select leg with { Shown = pose, Written = leg.Row.Viewport.ChangeCounter })))
               from updated in Transition(held => held with { Viewports = shown })
               from ended in unless(elapsed < _move.Span, Halt(unit)).As()
               select elapsed < _move.Span;
    }

    private static IO<Unit> Written(ViewportRef row, CameraPose pose)
        => IO.lift(() => Cameras.Write(row.Viewport, pose)) >> row.Commit;

    private IO<T> Unrecorded<T>(Seq<ViewportMotion> viewports, IO<T> body)
        => viewports.Exists(static leg => leg.Row.Pending.IsSome)
            ? SharedSetting.Hold(_document, nameof(RhinoDoc.UndoRecordingEnabled), () => _document.UndoRecordingEnabled,
                value => IO.lift(() => { _document.UndoRecordingEnabled = value; }), value: false).Bind(_ => body).Bracket()
            : body;

    // --- [RELEASE]

    private IO<Unit> Halt(Fin<Unit> outcome)
        => Transition(static state => state with { Phase = new Phase.Stopped() })
            .Bind(moved => unless(moved.Prior.Phase is Phase.Stopped,
                Released(moved.Prior.Phase).Finally(Finished(moved.Next).Finally(IO.lift(() => ignore(_ended.TrySetResult(outcome)))))).As())
            .OnUiThread().Uninterruptible();

    private IO<Unit> Finished(MotionState state)
        => state.Viewports.Filter(static leg => leg.Row.Pending.IsSome) switch {
            { IsEmpty: true } => unitIO,
            var details => Unrecorded(details, Products.Each(details.Map(static leg => Written(leg.Row, leg.Opening)))).Map(unit)
                >> Commits.Commit(_document, nameof(CameraMove), _move.Redraw, Products.Each(details.Map(static leg => Written(leg.Row, leg.Shown)))).Map(unit),
        };

    private static IO<Unit> Released(Phase prior)
        => IO.lift(() => Optional(prior as Phase.Running).Iter(static running => Application.Instance.AsyncInvoke(running.Source.Dispose)));
}
