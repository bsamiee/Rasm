using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CameraMove(ViewportSet Viewports, CameraPose To, NodaTime.Duration Span, Func<double, double> Progress, Redraw Redraw) {
    public CameraMove(ViewportSet viewports, CameraView to, NodaTime.Duration span, Func<double, double> progress, Redraw redraw)
        : this(viewports, to.Pose, span, progress, redraw) => Path = Some<Func<CameraView, Func<double, Fin<CameraView>>>>(start =>
            to.Sized(start.Pixels).Match(Succ: start.Toward, Fail: error => _ => Fin.Fail<CameraView>(error)));

    public Option<Func<Func<NodaTime.Duration, bool>, IO<Unit>>> Frames { get; init; }

    public Option<Func<CameraView, Func<double, Fin<CameraView>>>> Path { get; init; }

    public required TimeProvider Clock { get; init; }

    public IO<MotionHandle> Drive(RhinoDoc document)
        => (from duration in IO.lift(Fault.Unless(Span >= NodaTime.Duration.Zero, RhinoReason.OutOfRange, Span))
            from drawn in IO.lift(Fault.Unless(this is not { Redraw: Redraw.Silent, Frames.IsNone: true }, RhinoReason.Unsupported, (Redraw, Frames)))
            from rows in Viewport.Viewports.Resolve(document, Viewports)
            from present in IO.lift(Fault.Unless(!rows.IsEmpty, RhinoReason.Missing, Viewports))
            from legs in rows.MapM(row => Captured(document, row))
            from pushed in IO.lift(() => rows.Filter(static row => row.Pending.IsNone).Iter(static row => row.Viewport.PushViewProjection()))
            from handle in use(IO.lift(() => new MotionHandle(document, this, legs)), static motion => motion.Stop())
            from resumed in handle.Resume()
            select handle).OnMainThread;

    private static IO<(ViewportRef Row, CameraView Opening)> Captured(RhinoDoc document, ViewportRef row)
        => (from unlocked in IO.lift(Fault.Unless(!row.ProjectionLocked, RhinoReason.Declined, row.Viewport.Name))
            from camera in CameraSource.Read(document, row)
            select (row, camera)).Bracket();

    internal IO<Unit> Drawn(Func<NodaTime.Duration, bool> tick, Func<Error, IO<Unit>> failed)
        => Scopes.Forked(MainLoop.Continuous(
            from start in IO.lift(Clock.GetTimestamp)
            let step = MainLoop.Turn >> IO.lift(() => tick(Clock.GetElapsedTime(start).ToDuration())).OnMainThread
            from ended in step.RepeatUntil(static next => !next)
            select unit).OnMainThread
            | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), failed)).Map(unit);

}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class MotionHandle {

    // --- [STATE]

    private sealed record ViewportMotion(ViewportRef Row, CameraView Opening, Func<double, Fin<CameraView>> Path) {
        public CameraView Shown { get; init; } = Opening;
        public Guid Id { get; } = Row.Viewport.Id;
        public uint Written { get; init; } = Row.Viewport.ChangeCounter;
        public bool Current => Row.Viewport.Id == Id && Row.Viewport.ChangeCounter == Written && Row.Viewport.IsValidCamera && !Row.ProjectionLocked;

        public IO<ViewportMotion> At(RhinoDoc doc, double share)
            => from camera in IO.lift(Path(share))
               from written in when(!Shown.SameProjection(camera), Write(doc, Row, camera)).As()
               select this with { Shown = camera, Written = Row.Viewport.ChangeCounter };
    }

    private closed record Phase {
        public sealed record Running(EnvIO Source) : Phase;

        public sealed record Paused : Phase;

        public sealed record Stopped : Phase;
    }

    private sealed record MotionState(Seq<ViewportMotion> Viewports, NodaTime.Duration Start, NodaTime.Duration Clock, Option<NodaTime.Duration> Last, Phase Phase);

    private readonly RhinoDoc _document;
    private readonly CameraMove _move;
    private readonly TaskCompletionSource<Fin<Unit>> _ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Atom<(MotionState Prior, MotionState Next)> _state;

    internal MotionHandle(RhinoDoc document, CameraMove move, Seq<(ViewportRef Row, CameraView Opening)> legs) {
        Func<CameraView, Func<double, Fin<CameraView>>> path = move.Path.IfNone(start => Toward(start, move.To));
        MotionState opening = new(legs.Map(leg => new ViewportMotion(leg.Row, leg.Opening, path(leg.Opening))).Strict(),
            NodaTime.Duration.Zero, NodaTime.Duration.Zero, None, new Phase.Paused());
        (_document, _move, _state) = (document, move, Atom((Prior: opening, Next: opening)));
    }

    public IO<Unit> Completed => Session.Waited(_ended.Task.WaitAsync).Bind(static ended => IO.lift(ended));

    private IO<(MotionState Prior, MotionState Next)> Transition(Func<MotionState, MotionState> next) => _state.SwapIO(held => (Prior: held.Next, Next: next(held.Next)));

    // --- [CONTROL]

    public IO<Unit> Pause()
        => Transition(static state => state.Phase switch {
            Phase.Running => state with { Phase = new Phase.Paused(), Last = None },
            Phase.Paused or Phase.Stopped => state,
        })
            .Bind(static moved => Released(moved.Prior.Phase)).OnMainThread.Uninterrupted;

    public IO<Unit> Resume()
        => (from scope in IO.lift(static () => EnvIO.New(token: CancellationToken.None))
            from moved in Transition(state => state.Phase switch {
                Phase.Paused => state with { Phase = new Phase.Running(scope), Last = None },
                Phase.Running or Phase.Stopped => state,
            })
            from started in moved.Prior.Phase switch {
                Phase.Running => IO.lift(scope.Dispose),
                Phase.Paused => Framed(moved.Next.Viewports, scope).Scoped(scope) | @catch(error => Halt(error) >> IO.fail<Unit>(error)),
                Phase.Stopped => IO.lift(scope.Dispose) >> IO.fail<Unit>(Errors.Cancelled),
            }
            select unit).OnMainThread.Uninterrupted;

    public IO<Unit> Retarget(CameraPose goal) => Retarget(start => Toward(start, goal));

    public IO<Unit> Retarget(CameraView goal) => Retarget(start =>
        goal.Sized(start.Pixels).Match(Succ: start.Toward, Fail: error => _ => Fin.Fail<CameraView>(error)));

    public IO<Unit> Retarget(Func<CameraView, Func<double, Fin<CameraView>>> path)
        => Transition(state => state.Phase switch {
            Phase.Stopped => state,
            Phase.Running or Phase.Paused => state with { Start = state.Clock, Viewports = state.Viewports.Map(leg => leg with { Path = path(leg.Shown) }).Strict() },
        })
            .Bind(static moved => when(moved.Prior.Phase is Phase.Stopped, IO.fail<Unit>(Errors.Cancelled)).As()).OnMainThread;

    private static Func<double, Fin<CameraView>> Toward(CameraView start, CameraPose goal)
        => start.WithPose(goal).Match(Succ: start.Toward, Fail: error => _ => Fin.Fail<CameraView>(error));

    public IO<Unit> Stop() => Halt(unit);

    // --- [FRAMES]

    private IO<Unit> Framed(Seq<ViewportMotion> viewports, EnvIO scope)
        => from held in Viewports.Views(viewports.Map(static leg => leg.Row)).MapM(static view => use(() => new RhinoViewDynamicChange(view)))
           let frames = _move.Frames.IfNone(tick => _move.Drawn(tick, error => Failed(scope, error)))
           from linked in frames(now => Tick(scope, now))
           select unit;

    private IO<Unit> Failed(EnvIO scope, Error error)
        => _state.ValueIO.Bind(value => when(value.Next.Phase is Phase.Running run && ReferenceEquals(run.Source, scope),
            Halt(error)).As()).OnMainThread.Uninterrupted;

    private bool Tick(EnvIO scope, NodaTime.Duration now)
        => Session.Run(
                Transition(held => held.Phase switch {
                    Phase.Running run when ReferenceEquals(run.Source, scope) && held.Last.ForAll(last => last < now) =>
                        held with { Clock = held.Clock + held.Last.Map(last => now - last).IfNone(NodaTime.Duration.Zero), Last = now },
                    Phase.Running or Phase.Paused or Phase.Stopped => held,
                })
                    .Bind(moved => moved.Next.Phase switch {
                        Phase.Running run when ReferenceEquals(run.Source, scope) => moved.Prior.Last != moved.Next.Last ? Shown(moved.Next) : IO.pure(value: true),
                        Phase.Running or Phase.Paused or Phase.Stopped => IO.pure(value: false),
                    })
                    .Catch(error => Halt(error) >> IO.fail<bool>(error)).As().OnMainThread,
                nameof(CameraMove))
            .IfFail(alternative: false);

    private IO<bool> Shown(MotionState state) {
        Seq<ViewportMotion> live = state.Viewports.Filter(static leg => leg.Current).Strict();
        double share = _move.Span <= NodaTime.Duration.Zero ? 1d : double.Clamp((state.Clock - state.Start) / _move.Span, 0d, 1d);
        return live.IsEmpty
            ? Halt(Errors.Cancelled).Map(static _ => false)
            : from progress in IO.lift(() => _move.Progress(share))
              from shown in Commits.Drawn(_document, _move.Redraw, Unrecorded(live, live.MapM(leg => leg.At(_document, progress))))
              from updated in Transition(held => held with { Viewports = shown })
              from ended in when(share >= 1d, Halt(unit)).As()
              select share < 1d;
    }

    private static IO<Unit> Write(RhinoDoc doc, ViewportRef row, CameraView camera)
        => IO.lift(() => row.View is RhinoPageView ? camera.Write(row.Viewport) : CameraPlayer.Apply(doc, row, camera, record: false))
            >> row.Commit;

    private IO<T> Unrecorded<T>(Seq<ViewportMotion> viewports, IO<T> body)
        => iff(
                viewports.Exists(static leg => leg.Row.Pending.IsSome),
                Preference.Shared(_document, nameof(RhinoDoc.UndoRecordingEnabled), Preference.Of(
                        IO.lift(() => _document.UndoRecordingEnabled),
                        value => IO.lift(() => { _document.UndoRecordingEnabled = value; })))
                    .Held(value: false)
                    .Bind(_ => body)
                    .Bracket(),
                body)
            .As();

    // --- [RELEASE]

    private IO<Unit> Halt(Fin<Unit> outcome)
        => Transition(static state => state with { Phase = new Phase.Stopped() })
            .Bind(moved => unless(moved.Prior.Phase is Phase.Stopped,
                from closed in Calls.Each(Seq(Released(moved.Prior.Phase), Finished(moved.Next))).Map(unit).Try().runFin.As()
                let completed = (outcome, closed).Apply(static (_, _) => unit).As()
                from signaled in IO.lift(() => ignore(_ended.TrySetResult(completed)))
                from result in IO.lift(closed)
                select result).As())
            .OnMainThread
            .Uninterrupted;

    private IO<Unit> Finished(MotionState state)
        => state.Viewports.Filter(static leg => leg.Row.Pending.IsSome && leg.Current && !leg.Opening.SameProjection(leg.Shown)).Strict() switch {
            { IsEmpty: true } => unitIO,
            var details => Unrecorded(details, Calls.Each(details.Map(leg => Write(_document, leg.Row, leg.Opening)))).Map(unit)
                >> Commits.Commit(_document, nameof(CameraMove), Calls.Each(details.Map(leg => Write(_document, leg.Row, leg.Shown))), _move.Redraw).Map(unit),
        };

    private static IO<Unit> Released(Phase prior)
        => prior switch {
            Phase.Running { Source: var source } => MainLoop.Post(IO.lift(source.Dispose)),
            Phase.Paused or Phase.Stopped => unitIO,
        };
}
