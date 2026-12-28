using System.Drawing;
using Microsoft.VisualStudio.Threading;
using NodaTime;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RenderOpening(RenderEngine Engine, RhinoDoc Document, RenderTarget Target, RenderWindow Window, ViewInfo View, CameraView Camera) {
    internal Option<int> Limit { get; init; }
    internal Option<bool> DrawsObjects { get; init; }
    internal Func<ViewInfo, uint> Frame { get; init; } = static _ => 0u;
    internal required Func<RenderProgress, IO<Unit>> Shown { get; init; }
    internal Func<Fin<Unit>, IO<Unit>> Ended { get; init; } = static _ => unitIO;

    internal IO<RenderWork> Open(RenderFrame frame, SceneQueue scene, (Seq<RenderChannel> Filled, Seq<Guid> Unfilled) channels,
        Atom<RenderProgress> progress, AsyncAutoResetEvent turns)
        => from work in Engine.Open(new EngineStart(Document, Target, Camera, frame, scene) {
            Channels = channels.Filled,
            Unfilled = channels.Unfilled,
            Status = text => progress.SwapIO(held => held with { Status = Conversions.Present(text) }).Bind(Shown),
            Restart = progress.SwapIO(held => held.Restarted(Engine.Clock.GetCurrentInstant())).Map(unit) >> IO.lift(turns.Set),
        })
           from valid in IO.lift(work.Valid(DrawsObjects))
           from limited in progress.SwapIO(held => held with { Limit = held.Limit || work.Passes })
           select work;
}

internal sealed record PassState(CameraView Camera, uint Frame) {
    internal Option<SceneMotion> Scene { get; init; }
    internal Option<CameraView> Previous { get; init; }
    internal SceneChanges Changes { get; init; } = SceneChanges.None;
    internal int Restarts { get; init; }

    internal static bool Overlap(CameraView before, CameraView now) {
        return before.Unit == now.Unit && (before.Lens is CameraLens.Parallel) == (now.Lens is CameraLens.Parallel)
            && before.Frame.ZAxis * now.Frame.ZAxis > double.Cos(double.Pi / 4d)
            && Seq(now.Window.Near, now.TargetDepth, now.Window.Far).Exists(depth => {
                Rectangle3d sheet = now.SheetAt(depth);
                return Seq(0, 1, 2, 3).Map(sheet.Corner).Add(sheet.Center).Exists(Seen);
            });

        bool Seen(Point3d point) {
            Vector3d sight = point - before.Frame.Origin;
            double depth = -(sight * before.Frame.ZAxis);
            Rectangle3d sheet = before.SheetAt(depth);
            return (depth > 0d || before.Lens is CameraLens.Parallel)
                && sheet.X.IncludesParameter(sight * before.Frame.XAxis) && sheet.Y.IncludesParameter(sight * before.Frame.YAxis);
        }
    }

    internal PassState After(SceneChanges changes, CameraView camera, RenderProgress progress, Func<CameraView, CameraView, bool> keeps)
        => this with {
            Scene = Some(Scene.Match(Some: motion => motion.After(changes), None: () => SceneMotion.Of(changes))),
            Camera = camera,
            Frame = changes.Frame.IfNone(Frame),
            Previous = Previous.Filter(previous => progress.Restarts == Restarts && !changes.Relights && previous.Pixels == camera.Pixels && keeps(previous, camera)),
            Changes = changes,
            Restarts = progress.Restarts,
        };

    internal RenderPass Pass(int number)
        => new(number, new Rectangle(System.Drawing.Point.Empty, Camera.Pixels), Camera) {
            Previous = Previous,
            Changes = Changes,
            Motions = Scene.Map(static motion => motion.Motions).IfNone(HashMap<uint, InstanceMotion>()),
        };

    internal PassState Drawn => this with { Scene = Scene.Map(static motion => motion.Drawn), Previous = Some(Camera), Changes = SceneChanges.None };
}

internal sealed class RenderLoop {
    private sealed class EffectControl(Atom<RenderProgress> progress, RenderWork work) : PostEffectExecutionControl {
        private readonly Atom<(int Pass, HashSet<Guid> Ran, bool Ready)> _ran = Atom((0, HashSet<Guid>(), false));

        public override bool ReadyToExecutePostEffect(Guid pep_id)
            => work.EffectReady.ForAll(ready => Session.Run(ready(pep_id)).IfFail(alternative: false)) && (!work.EffectsOncePerPass || First(pep_id, progress.Value.Pass));

        private bool First(Guid effect, int pass)
            => _ran.Swap(held => held.Pass == pass
                ? (pass, held.Ran.TryAdd(effect), pass > 0 && !held.Ran.Contains(effect))
                : (pass, HashSet<Guid>().Add(effect), pass > 0)).Ready;
    }

    private readonly RenderOpening _opening;
    private readonly RenderFrame _frame;
    private readonly SceneQueue _scene;
    private readonly Atom<RenderProgress> _progress;
    private readonly AsyncAutoResetEvent _turns;

    private RenderLoop(RenderOpening opening, RenderFrame frame, SceneQueue scene, RenderWork work, Atom<RenderProgress> progress, AsyncAutoResetEvent turns)
        => (_opening, _frame, _scene, Work, _progress, _turns) = (opening, frame, scene, work, progress, turns);

    internal RenderWork Work { get; }

    internal RenderProgress Progress => _progress.Value;

    internal static IO<RenderLoop> Started(RenderOpening opening)
        => Scopes.Started<RenderLoop>(ready => Opened(opening).OnMainThread
            .Bind(loop => ready(loop) >> (loop.Rendered.OffMainThread.Ensuring(opening.Ended)
                | @catch(RhinoResults.NotCancelled, error => IO.lift(() => Session.Failed(error, opening.Engine.Caption.English))))).Bracket());

    private static IO<RenderLoop> Opened(RenderOpening opening)
        => from now in IO.lift(opening.Engine.Clock.GetCurrentInstant)
           let size = opening.Camera.Pixels
           let viewport = opening.Target as RenderTarget.Viewport
           let wires = opening.Engine.HostWireframe && viewport is null
           let progress = Atom(new RenderProgress(size, now, Pass: 0, opening.Limit, viewport is { ForCapture: true }))
           let turns = new AsyncAutoResetEvent()
           let frame = RenderFrame.Of(opening.Window)
           from sized in when(opening.Window.Size() != size, IO.lift(() => opening.Window.SetSize(size))).As()
           from requested in frame.RequestedChannels
           let channels = EngineStart.Assigned(opening.Engine.RenderChannels, requested, opening.Engine.InitialChannel.Filter(_ => viewport is null), wires)
           from added in frame.Add(channels.Filled)
           from scene in SceneQueue.Of(
               opening.Document, opening.View, opening.Engine.Scene(opening.Target) with { Frame = opening.Frame }, Optional(viewport).Bind(static shown => shown.Attributes), Some(IO.lift(turns.Set)))
           from world in scene.World
           from work in opening.Open(frame, scene, channels, progress, turns)
           from gated in when(work.EffectsOncePerPass || work.EffectReady.IsSome,
               use(() => new EffectControl(progress, work)).Bind(control => IO.lift(() => opening.Window.RegisterPostEffectExecutionControl(control)))).As()
           select new RenderLoop(opening, frame, scene, work, progress, turns);

    // --- [CONTROL]

    internal IO<Unit> Change(Func<RenderProgress, Instant, RenderProgress> change)
        => from now in IO.lift(_opening.Engine.Clock.GetCurrentInstant)
           from prior in _progress.ValueIO
           from next in _progress.SwapIO(held => change(held, now))
           from heard in when(prior.Control != next.Control, Work.Controlled.Map(controlled => controlled(next.Control)).IfNone(unitIO)).As()
           from woken in IO.lift(_turns.Set)
           from shown in _opening.Shown(next)
           select unit;

    // --- [PASSES]

    private IO<Unit> Rendered
        => Monad.recur(new PassState(_opening.Camera, _opening.Frame(_opening.View)), Turn).As()
            | @catch(RhinoResults.NotCancelled, error => Change((held, _) => held with { Failed = true, Status = Some(error.Message) }) >> IO.fail<Unit>(error));

    private K<IO, Next<PassState, Unit>> Turn(PassState state)
        => (from held in _progress.ValueIO
            from changes in held.Listens ? _scene.Take : IO.pure(SceneChanges.None)
            from progress in changes.IsEmpty ? IO.pure(held) : Disturbed(held)
            from camera in IO.lift(progress.Size is { Width: > 0, Height: > 0 } size
                ? changes.View.Filter(_ => _opening.Target is RenderTarget.Viewport { ForCapture: false }).IfNone(state.Camera).Sized(size)
                : state.Camera)
            let next = state.After(changes, camera, progress, _opening.Engine.KeepsHistory)
            from turned in progress switch {
                { Rests: false } => Drawn(next, progress),
                { Completed: true } when _opening.Target is RenderTarget.Window => IO.pure(Next.Done<PassState, Unit>(unit)),
                _ => Woken.Map(_ => Next.Loop<PassState, Unit>(next)),
            }
            select turned).Bracket();

    private IO<RenderProgress> Disturbed(RenderProgress held)
        => held.PausedAt.IsSome
            ? Change(static (paused, now) => paused.Changed(now)).Bind(_ => _progress.ValueIO)
            : IO.lift(_opening.Engine.Clock.GetCurrentInstant).Bind(now => _progress.SwapIO(running => running.Changed(now)));

    private IO<Unit> Woken => IO.liftAsync(environment => _turns.WaitAsync(environment.Token).ToUnit());

    private IO<Next<PassState, Unit>> Drawn(PassState state, RenderProgress progress)
        => from sized in when(_opening.Window.Size() != progress.Size, IO.lift(() => _opening.Window.SetSize(progress.Size))).As()
           let areas = RenderPass.Areas(progress.Size, Work.Area)
           let pass = state.Pass(progress.Pass)
           from outcome in areas.Index().FoldWhileM((Whole: true, Done: Some(1d)), (held, row) => Filled(pass.In(row.Item), progress.Restarts, (row.Index + 1d) / areas.Count, held.Done))
           from shown in when(outcome.Whole, _progress.SwapIO(held => held.Restarts == progress.Restarts ? held.Passed(outcome.Done, state.Frame) : held).Bind(_opening.Shown)).As()
           select Next.Loop<PassState, Unit>(outcome.Whole ? state.Drawn : state);

    private IO<Next<(bool Whole, Option<double> Done), (bool Whole, Option<double> Done)>> Filled(RenderPass pass, int restarts, double portion, Option<double> done)
        => from resumed in _progress.ValueIO.Bind(held => held.PausedAt.IsSome && (held.Locked || !_scene.HasChanges) ? Woken.Map(static _ => false) : IO.pure(value: true))
            .RepeatUntil(static resumed => resumed).Map(unit)
           from progress in _progress.ValueIO
           from next in pass.Opens || progress.Restarts == restarts
               ? Painted(pass, portion).Map(share => Next.Loop<(bool, Option<double>), (bool, Option<double>)>((true, from least in done from here in share select double.Min(least, here))))
               : IO.pure(Next.Done<(bool, Option<double>), (bool, Option<double>)>((false, None)))
           select next;

    private IO<Option<double>> Painted(RenderPass pass, double portion)
        => from share in Work.Pass(pass)
           from published in unless(_opening.Target is RenderTarget.Viewport,
               from invalidated in _frame.Invalidate(Some(pass.Area))
               from progress in _progress.SwapIO(held => held with { Portion = portion })
               from shown in _opening.Shown(progress)
               select unit).As()
           select share;
}
