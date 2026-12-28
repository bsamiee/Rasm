using System.ComponentModel;
using Eto.Forms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Motion;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CameraLoop { Once, Repeat, PingPong }

[Description("Moves the cameras of views along a track, which each view makes from where it stands. A person can take a view at any moment")]
public sealed record CameraMove(ViewportSet Viewports, Func<CameraView, Fin<CameraTrack>> Track) {
    public required TimeProvider Clock { get; init; }

    public double Speed { get; init; } = 1d;

    public CameraLoop Loop { get; init; }

    public Option<NodaTime.Duration> Start { get; init; }

    public Option<double> FrameRate { get; init; }

    [Description("Way back to the track once a person lets go of a view. The time of the move waits for them. Without one they keep the view, and the move ends in it")]
    public Option<TimingCurve> Rejoin { get; init; }

    [Description("Time a view has to rest before it counts as let go")]
    public NodaTime.Duration Settling { get; init; } = NodaTime.Duration.FromMilliseconds(250);

    [Description("Gives each view its first camera back at the end, unless a person has the view then")]
    public bool Returns { get; init; }

    public Option<Redraw> Drawing { get; init; }

    [Description("Supplies the frames, in place of the display's or those of the rate. It is handed the tick to call with the time, which answers whether another is wanted")]
    public Option<Func<Func<NodaTime.Duration, bool>, IO<Unit>>> Frames { get; init; }

    [Description("Runs after each change with the time reached on the first view's track")]
    public Func<NodaTime.Duration, IO<Unit>>? Shown { get; init; }

    public IO<MotionHandle> Drive(RhinoDoc document)
        => (from paced in IO.lift(Fault.Unless(double.IsFinite(Speed) && Speed is not 0d && FrameRate.ForAll(static rate => rate is > 0d and < double.PositiveInfinity),
                RhinoReason.OutOfRange, (Speed, FrameRate)))
            from drawn in IO.lift(Fault.Unless(Frames.IsSome || !Drawing.Exists(static policy => policy is Redraw.Silent), RhinoReason.Unsupported, Drawing))
            from rows in Viewport.Viewports.Resolve(document, Viewports)
            from present in IO.lift(Fault.Unless(!rows.IsEmpty, RhinoReason.Missing, Viewports))
            from opened in rows.MapM(row => MotionHandle.Opened(document, this, row))
            from handle in Scopes.Acquired(IO.lift(() => new MotionHandle(document, this, opened)), static motion => motion.Stop())
            from pushed in unless(Returns, IO.lift(() => rows.Filter(static row => row.Pending.IsNone).Iter(static row => row.Viewport.PushViewProjection()))).As()
            from resumed in handle.Resume()
            select handle).OnMainThread;
}

public sealed class MotionHandle {
    internal sealed record Leg(ViewportRef Row, CameraView Opening, CameraTrack Track, Option<CameraSequence> Steps) {
        internal CameraView Shown { get; init; } = Opening;

        internal Option<double> Share { get; init; }

        internal uint Written { get; init; } = Row.Viewport.ChangeCounter;

        internal Option<(uint Counter, NodaTime.Duration Since)> Taken { get; init; }

        internal Option<(CameraView From, NodaTime.Duration Since)> Rejoining { get; init; }

        private Guid Id { get; } = Row.Viewport.Id;

        internal bool IsServed => Row.Viewport.Id == Id && Row.Viewport.IsValidCamera && !Row.ProjectionLocked;

        internal bool IsUntouched => IsServed && Taken.IsNone && Row.Viewport.ChangeCounter == Written;

        internal NodaTime.Duration At => Track.Length * Share.IfNone(0d);

        internal Fin<Leg> Following(Func<CameraView, Fin<CameraTrack>> track, Option<double> rate)
            => from next in track(Shown)
               from steps in rate.Traverse(next.Sequence).As()
               select this with { Track = next, Steps = steps, Rejoining = None, Share = None };

        internal (double Share, bool Ended) Reached(double position, double speed, CameraLoop loop) {
            return Track.Length > NodaTime.Duration.Zero ? Shared() : (1d, true);

            (double Share, bool Ended) Shared() {
                (double at, bool ended) = Steps.Match(
                    Some: steps => Folded(Whole(double.Round(position * steps.Rate, 6, MidpointRounding.AwayFromZero)), steps.Count - 1, steps.Count),
                    None: () => Folded(position / Track.Length.TotalSeconds, last: 1d, period: 1d));
                return (Steps.Map(steps => steps.Share((int)at)).IfNone(at), ended);
            }

            double Whole(double step) => speed > 0d ? double.Floor(step) : double.Ceiling(step);

            (double At, bool Ended) Folded(double at, double last, double period)
                => loop switch {
                    CameraLoop.Repeat => (at - period * double.Floor(at / period), false),
                    CameraLoop.PingPong when last > 0d => (last - double.Abs(at - 2d * last * double.Floor(at / (2d * last)) - last), false),
                    CameraLoop.Once or CameraLoop.PingPong => (double.Clamp(at, 0d, last), speed > 0d ? at >= period : at <= last - period),
                };
        }
    }

    private closed record Phase {
        public sealed record Running(EnvIO Source) : Phase;

        public sealed record Paused : Phase;

        public sealed record Stopped : Phase;
    }

    private sealed record MotionState(Seq<Leg> Legs, double Position, double Speed, Option<NodaTime.Duration> Last, Phase Phase) {
        internal static double Beginning(Seq<Leg> legs, double speed)
            => speed > 0d ? 0d : legs.Map(static leg => leg.Track.Length.TotalSeconds).Fold(0d, double.Max);

        internal MotionState Advanced(NodaTime.Duration now)
            => this with {
                Position = Position + (Legs.Exists(static leg => leg.Taken.IsSome) ? 0d : Speed * Last.Map(last => (now - last).TotalSeconds).IfNone(0d)),
                Last = now,
            };
    }

    private readonly RhinoDoc _document;
    private readonly CameraMove _move;
    private readonly TaskCompletionSource<Fin<Unit>> _ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Ref<MotionState> _state;

    internal MotionHandle(RhinoDoc document, CameraMove move, Seq<Leg> legs)
        => (_document, _move, _state) = (document, move, Ref(new MotionState(legs,
            move.Start.Map(static start => start.TotalSeconds).IfNone(() => MotionState.Beginning(legs, move.Speed)), move.Speed, None, new Phase.Paused())));

    internal static IO<Leg> Opened(RhinoDoc document, CameraMove move, ViewportRef row)
        => from unlocked in IO.lift(Fault.Unless(!row.ProjectionLocked, RhinoReason.Declined, row.Viewport.Name))
           from camera in CameraView.Read(document, row)
           from track in IO.lift(() => move.Track(camera))
           from steps in IO.lift(move.FrameRate.Traverse(track.Sequence).As())
           select new Leg(row, camera, track, steps);

    public IO<Unit> Completed => Session.Waited(_ended.Task.WaitAsync).Bind(static ended => IO.lift(ended));

    public IO<NodaTime.Duration> Position => Held.Map(static state => state.Legs.Head.Map(static leg => leg.At).IfNone(NodaTime.Duration.Zero));

    private IO<MotionState> Held => atomicIO(() => _state.Value);

    private IO<(MotionState Prior, MotionState Next)> Transition(Func<MotionState, MotionState> next) => atomicIO(() => (Prior: _state.Value, Next: _state.Swap(next)));

    // --- [CONTROL]

    public IO<Unit> Pause()
        => Transition(static state => state.Phase switch {
            Phase.Running => state with { Phase = new Phase.Paused(), Last = None },
            Phase.Paused or Phase.Stopped => state,
        })
            .Bind(static moved => Released(moved.Prior.Phase)).OnMainThread.Uninterrupted;

    public IO<Unit> Resume()
        => IO.env.Bind(parent => (from scope in IO.lift(() => EnvIO.New(token: parent.Token))
                                  from moved in Transition(state => state.Phase is Phase.Paused ? state with { Phase = new Phase.Running(scope), Last = None } : state)
                                  from started in moved.Prior.Phase switch {
                                      Phase.Running => IO.lift(scope.Dispose),
                                      Phase.Paused => Framed(moved.Next.Legs, scope).Scoped(scope).Ensuring(outcome => outcome.Match(
                                          Succ: static _ => unitIO, Fail: error => Failed(scope, error))),
                                      Phase.Stopped => IO.lift(scope.Dispose) >> IO.fail<Unit>(Errors.Cancelled),
                                  }
                                  select unit).OnMainThread.Uninterrupted);

    public IO<Unit> Pace(double speed)
        => IO.lift(Fault.Unless(double.IsFinite(speed) && speed is not 0d, RhinoReason.OutOfRange, speed)) >> Changed(state => state with { Speed = speed }).Map(unit);

    public IO<Unit> Retarget(Func<CameraView, Fin<CameraTrack>> track)
        => (from state in Held
            from legs in IO.lift(() => state.Legs.Traverse(leg => leg.Following(track, _move.FrameRate)).As())
            from moved in Changed(held => held with { Legs = legs.Strict(), Position = MotionState.Beginning(legs, held.Speed) })
            select unit).OnMainThread;

    public IO<Unit> Seek(NodaTime.Duration position)
        => (from moved in Changed(state => state with { Position = position.TotalSeconds })
            from shown in when(moved.Phase is Phase.Paused,
                from legs in Moved(moved with {
                    Legs = moved.Legs.Filter(static leg => leg.IsServed)
                        .Map(static leg => leg with { Written = leg.Row.Viewport.ChangeCounter, Taken = None, Rejoining = None }).Strict(),
                }, NodaTime.Duration.Zero)
                from kept in Transition(held => ReferenceEquals(held, moved) ? held with { Legs = legs } : held)
                select unit).As()
            select unit).OnMainThread;

    public IO<Unit> Stop() => Halt(unit);

    private IO<MotionState> Changed(Func<MotionState, MotionState> next)
        => Transition(state => state.Phase is Phase.Stopped ? state : next(state))
            .Bind(static moved => moved.Next.Phase is Phase.Stopped ? IO.fail<MotionState>(Errors.Cancelled) : IO.pure(moved.Next));

    // --- [FRAMES]

    private IO<Unit> Framed(Seq<Leg> legs, EnvIO scope)
        => from cancel in use(() => scope.Token.Register(() => ignore(MainLoop.Post(Failed(scope, Errors.Cancelled)).RunSafe().IfFail(static error => Session.Failed(error)))))
           from held in Viewports.Views(legs.Map(static leg => leg.Row)).IterM(static view => use(() => new RhinoViewDynamicChange(view)).Map(unit))
           let frames = _move.Frames.IfNone(tick => Ticking(tick, scope))
           from linked in frames(now => Tick(scope, now))
           select unit;

    private IO<Unit> Ticking(Func<NodaTime.Duration, bool> tick, EnvIO scope) {
        IO<Unit> Ticks(Func<NodaTime.Duration, IO<Unit>> wait)
            => from start in IO.lift(_move.Clock.GetTimestamp)
               let elapsed = IO.lift(() => _move.Clock.GetElapsedTime(start).ToDuration())
               let step = elapsed.Bind(wait) >> elapsed.Bind(now => IO.lift(() => tick(now)).OnMainThread)
               from ended in step.RepeatUntil(static next => !next)
               select unit;

        return Scopes.Forked(_move.FrameRate.Match(
                Some: rate => Ticks(now => NextStep(rate, now)),
                None: () => MainLoop.Continuous(Ticks(static _ => MainLoop.Turn)).OnMainThread)
            | @catch(static error => !error.Is(Errors.Cancelled), error => Failed(scope, error))).Map(unit);
    }

    private IO<Unit> NextStep(double rate, NodaTime.Duration now)
        => Held.Bind(state => {
            const double Watching = 0.1d;
            double step = double.Round(state.Position * rate, 6, MidpointRounding.AwayFromZero);
            double left = (state.Speed > 0d ? double.Floor(step) + 1d - step : step - double.Ceiling(step) + 1d) / (rate * double.Abs(state.Speed));
            double spent = state.Last.Map(last => (now - last).TotalSeconds).IfNone(left);
            return Session.Waited(token => Task.Delay(TimeSpan.FromSeconds(double.Clamp(left - spent, 0d, Watching)), _move.Clock, token).ToUnit());
        });

    private IO<Unit> Failed(EnvIO scope, Error error)
        => Held.Bind(state => when(state.Phase is Phase.Running run && ReferenceEquals(run.Source, scope), Halt(error)).As()).OnMainThread.Uninterrupted;

    private bool Tick(EnvIO scope, NodaTime.Duration now)
        => Session.Run(
                Transition(held => held.Phase is Phase.Running run && ReferenceEquals(run.Source, scope) && held.Last.ForAll(last => last < now) ? held.Advanced(now) : held)
                    .Bind(moved => moved.Next.Phase switch {
                        Phase.Running run when ReferenceEquals(run.Source, scope) => moved.Prior.Last != moved.Next.Last ? Stepped(moved.Next, now) : IO.pure(value: true),
                        Phase.Running or Phase.Paused or Phase.Stopped => IO.pure(value: false),
                    })
                    .Catch(error => Halt(error) >> IO.fail<bool>(error)).As().OnMainThread,
                nameof(CameraMove))
            .IfFail(alternative: false);

    private IO<bool> Stepped(MotionState state, NodaTime.Duration now)
        => from legs in state.Legs.ChooseM(leg => Watched(leg, now))
           from next in legs.IsEmpty ? Halt(Errors.Cancelled).Map(static _ => false) : (
               from moved in Moved(state with { Legs = legs }, now)
               from updated in Transition(held => ReferenceEquals(held, state) ? held with { Legs = moved } : held)
               let ended = ReferenceEquals(updated.Prior, state) && moved.ForAll(leg =>
                   leg.Taken.IsNone && leg.Rejoining.IsNone && leg.Reached(state.Position, state.Speed, _move.Loop).Ended)
               from halted in when(ended, Halt(unit)).As()
               select updated.Next.Phase == state.Phase && !ended)
           select next;

    private IO<Option<Leg>> Watched(Leg leg, NodaTime.Duration now) {
        return leg switch {
            { IsServed: false } => IO.pure(Option<Leg>.None),
            { IsUntouched: true } => IO.pure(Some(leg)),
            _ => _move.Rejoin.Traverse(_ => Taken(leg.Row.Viewport.ChangeCounter)).As(),
        };

        IO<Leg> Taken(uint counter)
            => leg.Taken.Filter(taken => taken.Counter == counter && !IsPressed).Match(
                Some: taken => now - taken.Since < _move.Settling ? IO.pure(leg)
                    : CameraView.Read(_document, leg.Row).Map(camera => leg with { Shown = camera, Written = counter, Taken = None, Rejoining = Some((camera, now)) }),
                None: () => IO.pure(leg with { Taken = Some((counter, now)) }));
    }

    private static bool IsPressed => Application.Instance is not null && Mouse.Buttons is not MouseButtons.None;

    private IO<Seq<Leg>> Moved(MotionState state, NodaTime.Duration now)
        => Drawn(state.Legs, state.Legs.MapM(leg => leg.Taken.IsSome ? IO.pure(leg) : Placed(leg, state, now)).Bind(legs => Told(state.Legs, legs)));

    private IO<Leg> Placed(Leg leg, MotionState state, NodaTime.Duration now)
        => from reached in IO.lift(() => leg.Reached(state.Position, state.Speed, _move.Loop))
           from goal in IO.lift(() => leg.Track.At(reached.Share).Bind(view => view.Fitted(_document, leg.Row)))
           let rejoining = from held in leg.Rejoining
                           from curve in _move.Rejoin
                           from reach in curve.At(now - held.Since)
                           select (held.From, Share: double.Clamp(reach.Progress, 0d, 1d))
           from camera in IO.lift(() => rejoining.Match(Some: blend => blend.From.Toward(goal)(blend.Share), None: () => goal))
           from written in when(!leg.Shown.SameProjection(camera), Written(leg.Row, camera)).As()
           select leg with { Shown = camera, Share = reached.Share, Written = leg.Row.Viewport.ChangeCounter, Rejoining = leg.Rejoining.Filter(_ => rejoining.IsSome) };

    private IO<Seq<Leg>> Told(Seq<Leg> before, Seq<Leg> after)
        => when(_move.Shown is not null && before.Head.Bind(static leg => leg.Share) != after.Head.Bind(static leg => leg.Share),
            after.Head.Traverse(leg => _move.Shown?.Invoke(leg.At) ?? unitIO).As().Map(unit)).As().Map(_ => after);

    private IO<Unit> Written(ViewportRef row, CameraView camera) => IO.lift(() => camera.Placed(row, record: false)) >> row.Commit;

    private IO<Seq<Leg>> Drawn(Seq<Leg> before, IO<Seq<Leg>> body)
        => Unrecorded(before, _move.Drawing.Match(
            Some: policy => Commits.Drawn(_document, policy, body),
            None: () => body.Bind(after => Viewports.Views(after.Zip(before).Filter(static pair => !ReferenceEquals(pair.First.Shown, pair.Second.Shown))
                .Map(static pair => pair.First.Row)).IterM(static view => IO.lift(view.Redraw)).Map(_ => after))));

    private IO<T> Unrecorded<T>(Seq<Leg> legs, IO<T> body)
        => legs.Exists(static leg => leg.Row.Pending.IsSome)
            ? Preference.Shared(_document, nameof(RhinoDoc.UndoRecordingEnabled), Preference.Of(
                    IO.lift(() => _document.UndoRecordingEnabled),
                    value => IO.lift(() => { _document.UndoRecordingEnabled = value; })))
                .Held(value: false).Bind(_ => body).Bracket()
            : body;

    // --- [CLEANUP]

    private IO<Unit> Halt(Fin<Unit> outcome)
        => Transition(static state => state with { Phase = new Phase.Stopped() })
            .Bind(moved => unless(moved.Prior.Phase is Phase.Stopped,
                from closed in Calls.Each(Seq(Released(moved.Prior.Phase), Finished(moved.Next.Legs))).Map(unit).Try().runFin.As()
                let completed = (outcome, closed).Apply(static (_, _) => unit).As()
                from signaled in IO.lift(() => ignore(_ended.TrySetResult(completed)))
                from result in IO.lift(closed)
                select result).As())
            .OnMainThread
            .Uninterrupted;

    private IO<Unit> Finished(Seq<Leg> legs) {
        Seq<Leg> moved = legs.Filter(static leg => leg.IsUntouched && !leg.Opening.SameProjection(leg.Shown)).Strict();
        Seq<Leg> details = moved.Filter(static leg => leg.Row.Pending.IsSome).Strict();
        return _move.Returns
            ? Drawn(moved, Calls.Each(moved.Map(leg => IO.lift(() => leg.Opening.Fitted(_document, leg.Row)).Bind(camera => Written(leg.Row, camera))
                .Map(_ => leg with { Shown = leg.Opening })))).Map(unit)
            : unless(details.IsEmpty, Unrecorded(details, Calls.Each(details.Map(leg => Written(leg.Row, leg.Opening)))).Map(unit)
                >> Commits.Commit(_document, nameof(CameraMove), Calls.Each(details.Map(leg => Written(leg.Row, leg.Shown))), _move.Drawing).Map(unit)).As();
    }

    private static IO<Unit> Released(Phase prior)
        => prior switch {
            Phase.Running { Source: var source } => MainLoop.Post(IO.lift(source.Dispose)),
            Phase.Paused or Phase.Stopped => unitIO,
        };
}
