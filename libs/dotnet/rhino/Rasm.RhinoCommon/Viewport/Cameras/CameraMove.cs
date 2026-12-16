using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CameraMove(ViewportSet Viewports, CameraPose To, NodaTime.Duration Span, Func<double, double> Progress, Redraw Redraw) {
    public Option<Func<Func<NodaTime.Duration, bool>, IO<Unit>>> Frames { get; init; }

    public TimeProvider Clock { get; init; } = TimeProvider.System;

    public IO<MotionHandle> Drive(RhinoDoc document)
        => from drawn in IO.lift(Fault.Unless(this is not { Redraw: Redraw.Silent, Frames.IsNone: true }, RhinoReason.Unsupported, (Redraw, Frames)))
           from rows in Viewport.Viewports.Resolve(document, Viewports)
           from legs in rows.MapM(static row => use(() => new ViewportInfo(row.Viewport)).Bind(camera => IO.lift(CameraPose.Of(camera))).Bracket().Map(pose => (Row: row, Opening: pose)))
           from pushed in IO.lift(() => rows.Filter(static row => row.Pending.IsNone).Iter(static row => row.Viewport.PushViewProjection()))
           from handle in use(IO.lift(() => new MotionHandle(document, this, Frames.IfNone(tick => Drawn(rows, tick)), legs)), static motion => motion.Stop())
           from resumed in handle.Resume()
           select handle;

    private IO<Unit> Drawn(Seq<ViewportRef> rows, Func<NodaTime.Duration, bool> tick)
        => (from start in IO.lift(Clock.GetTimestamp)
            let moved = toHashSet(rows.Map(static row => row.Viewport.Id))
            from ticking in HostEvent.Of<DrawEventArgs>(static h => DisplayPipeline.DrawForeground += h, static h => DisplayPipeline.DrawForeground -= h)
                .Choose(args => Conversions.Present(moved.Contains(args.Viewport.Id), unit))
                .PerTurn
                .Within(_ => IO.lift(() => ignore(tick(Clock.GetElapsedTime(start).ToDuration()))))
            from redrawn in IO.lift(() => Viewport.Viewports.Views(rows).Iter(static view => view.Redraw()))
            select unit).OnMainThread;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class MotionHandle {

    // --- [STATE]

    private sealed record ViewportMotion(ViewportRef Row, CameraPose Opening, Func<double, Fin<CameraPose>> Path) {
        public CameraPose Shown { get; init; } = Opening;
        public uint Written { get; init; } = Row.Viewport.ChangeCounter;
    }

    private closed record Phase {
        public sealed record Running(EnvIO Source) : Phase;

        public sealed record Paused : Phase;

        public sealed record Stopped : Phase;
    }

    private sealed record MotionState(Seq<ViewportMotion> Viewports, NodaTime.Duration Start, NodaTime.Duration Clock, Option<NodaTime.Duration> Last, Phase Phase);

    private readonly RhinoDoc _document;
    private readonly CameraMove _move;
    private readonly Func<Func<NodaTime.Duration, bool>, IO<Unit>> _frames;
    private readonly TaskCompletionSource<Fin<Unit>> _ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Atom<(MotionState Prior, MotionState Next)> _state;

    internal MotionHandle(RhinoDoc document, CameraMove move, Func<Func<NodaTime.Duration, bool>, IO<Unit>> frames, Seq<(ViewportRef Row, CameraPose Opening)> legs)
        => (_document, _move, _frames, _state) = (
            document, move, frames,
            map(
                new MotionState(legs.Map(leg => new ViewportMotion(leg.Row, leg.Opening, leg.Opening.Toward(move.To))).Strict(), NodaTime.Duration.Zero, NodaTime.Duration.Zero, None, new Phase.Paused()),
                static opening => Atom((Prior: opening, Next: opening))));

    public IO<Unit> Completed => Session.Waited(_ended.Task.WaitAsync).Bind(static ended => IO.lift(ended));

    private IO<(MotionState Prior, MotionState Next)> Transition(Func<MotionState, MotionState> next) => _state.SwapIO(held => (Prior: held.Next, Next: next(held.Next)));

    // --- [CONTROL]

    public IO<Unit> Pause()
        => Transition(static state => state.Phase switch {
            Phase.Running => state with { Phase = new Phase.Paused(), Last = None },
            Phase.Paused or Phase.Stopped => state,
        })
            .Bind(static moved => Released(moved.Prior.Phase)).Uninterruptible();

    public IO<Unit> Resume()
        => from scope in IO.lift(static () => EnvIO.New(token: CancellationToken.None))
           from moved in Transition(state => state.Phase switch {
               Phase.Paused => state with { Phase = new Phase.Running(scope), Last = None },
               Phase.Running or Phase.Stopped => state,
           })
           from started in moved.Prior.Phase switch {
               Phase.Running => IO.lift(scope.Dispose),
               Phase.Paused => Framed(moved.Next.Viewports).Scoped(scope) | @catch(error => Halt(error) >> IO.fail<Unit>(error)),
               Phase.Stopped => IO.lift(scope.Dispose) >> IO.fail<Unit>(Errors.Cancelled),
           }
           select unit;

    public IO<Unit> Retarget(CameraPose goal)
        => Transition(state => state.Phase switch {
            Phase.Stopped => state,
            Phase.Running or Phase.Paused => state with { Start = state.Clock, Viewports = state.Viewports.Map(leg => leg with { Path = leg.Shown.Toward(goal) }).Strict() },
        })
            .Bind(static moved => when(moved.Prior.Phase is Phase.Stopped, IO.fail<Unit>(Errors.Cancelled)).As());

    public IO<Unit> Stop() => Halt(unit);

    // --- [FRAMES]

    private IO<Unit> Framed(Seq<ViewportMotion> viewports)
        => from held in Viewport.Viewports.Views(viewports.Map(static leg => leg.Row)).MapM(static view => use(() => new RhinoViewDynamicChange(view))).OnMainThread
           from linked in _frames(Tick)
           select unit;

    private bool Tick(NodaTime.Duration now)
        => Session.Run(
                Transition(held => held.Phase switch {
                    Phase.Running => held with { Clock = held.Clock + held.Last.Map(last => now - last).IfNone(NodaTime.Duration.Zero), Last = now },
                    Phase.Paused or Phase.Stopped => held,
                })
                    .Bind(moved => moved.Next.Phase switch {
                        Phase.Running => Shown(moved.Next),
                        Phase.Paused or Phase.Stopped => IO.pure(false),
                    })
                    .Catch(error => Halt(error) >> IO.fail<bool>(error)).As(),
                nameof(CameraMove))
            .IfFail(false);

    private IO<bool> Shown(MotionState state) {
        double share = ((state.Clock - state.Start).TotalNanoseconds / _move.Span.TotalNanoseconds) switch {
            < 1d and var part => part,
            _ => 1d,
        };
        return from shown in Commits.Drawn(_document, _move.Redraw, Unrecorded(state.Viewports, state.Viewports
                   .Filter(static leg => leg.Row.Viewport.ChangeCounter == leg.Written)
                   .MapM(leg =>
                       from pose in IO.lift(leg.Path(_move.Progress(share)))
                       from written in Written(leg.Row, pose)
                       select leg with { Shown = pose, Written = leg.Row.Viewport.ChangeCounter })))
               from updated in Transition(held => held with { Viewports = shown })
               from ended in when(share is 1d, Halt(unit)).As()
               select share < 1d;
    }

    private static IO<Unit> Written(ViewportRef row, CameraPose pose) => IO.lift(() => CameraPose.Edit(row.Viewport, pose.Write)) >> row.Commit;

    private IO<T> Unrecorded<T>(Seq<ViewportMotion> viewports, IO<T> body)
        => iff(
                viewports.Exists(static leg => leg.Row.Pending.IsSome),
                Preference.Shared(_document, nameof(RhinoDoc.UndoRecordingEnabled), Preference.Of(
                        IO.lift(() => _document.UndoRecordingEnabled),
                        value => IO.lift(() => { _document.UndoRecordingEnabled = value; })))
                    .Held(false)
                    .Bind(_ => body)
                    .Bracket(),
                body)
            .As();

    // --- [RELEASE]

    private IO<Unit> Halt(Fin<Unit> outcome)
        => Transition(static state => state with { Phase = new Phase.Stopped() })
            .Bind(moved => unless(moved.Prior.Phase is Phase.Stopped,
                Released(moved.Prior.Phase).Ensuring(Finished(moved.Next).Ensuring(IO.lift(() => ignore(_ended.TrySetResult(outcome)))))).As())
            .OnMainThread
            .Uninterruptible();

    private IO<Unit> Finished(MotionState state)
        => state.Viewports.Filter(static leg => leg.Row.Pending.IsSome) switch {
            { IsEmpty: true } => unitIO,
            var details => Unrecorded(details, Products.Each(details.Map(static leg => Written(leg.Row, leg.Opening)))).Map(unit)
                >> Commits.Commit(_document, nameof(CameraMove), Products.Each(details.Map(static leg => Written(leg.Row, leg.Shown))), _move.Redraw).Map(unit),
        };

    private static IO<Unit> Released(Phase prior)
        => prior switch {
            Phase.Running { Source: var source } => MainLoop.Post(IO.lift(source.Dispose)),
            Phase.Paused or Phase.Stopped => unitIO,
        };
}
