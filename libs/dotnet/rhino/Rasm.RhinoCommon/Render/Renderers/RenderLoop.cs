using System.Drawing;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Renderers;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RenderOpening(RenderEngine Engine, RhinoDoc Document, RenderTarget Target, RenderWindow Window, ViewInfo View, CameraView Camera) {
    internal Option<int> Limit { get; init; }
    internal Func<ViewInfo, uint> Frame { get; init; } = static _ => 0u;
    internal required Func<RenderProgress, IO<Unit>> Shown { get; init; }
    internal Func<Fin<Unit>, IO<Unit>> Ended { get; init; } = static _ => unitIO;
}

internal sealed class RenderLoop {
    private sealed class EffectControl(Atom<RenderProgress> progress, EffectGate gate) : PostEffectExecutionControl {
        private readonly Atom<(int Pass, HashSet<Guid> Ran, bool Ready)> _ran = Atom((0, HashSet<Guid>(), false));

        public override bool ReadyToExecutePostEffect(Guid pep_id)
            => gate switch {
                EffectGate.Always => true,
                EffectGate.PerPass => Ready(pep_id, progress.Value.Pass),
                EffectGate.When { Ready: var ready } => Session.Run(ready(pep_id)).IfFail(alternative: false),
            };

        private bool Ready(Guid effect, int pass)
            => _ran.Swap(held => held.Pass == pass
                ? (pass, held.Ran.TryAdd(effect), pass > 0 && !held.Ran.Contains(effect))
                : (pass, HashSet<Guid>().Add(effect), pass > 0)).Ready;
    }

    private readonly RenderOpening _opening;
    private readonly RenderFrame _frame;
    private readonly SceneQueue _scene;
    private readonly RenderWork _work;
    private readonly Atom<RenderProgress> _progress;
    private readonly AsyncAutoResetEvent _turns;
    private readonly PassState _first;

    private RenderLoop(RenderOpening opening, RenderFrame frame, SceneQueue scene, RenderWork work, Atom<RenderProgress> progress, AsyncAutoResetEvent turns)
        => (_opening, _frame, _scene, _work, _progress, _turns, _first)
            = (opening, frame, scene, work, progress, turns, new PassState(opening.Camera, opening.Frame(opening.View)));

    internal RenderWork Work => _work;

    internal RenderProgress Progress => _progress.Value;

    internal static IO<RenderLoop> Started(RenderOpening opening)
        => Scopes.Started<RenderLoop>(ready => Opened(opening).OnMainThread
            .Bind(loop => ready(loop) >> (loop.Rendered.Ensuring(opening.Ended)
                | @catch(static error => !error.Is(Errors.Cancelled), error => IO.lift(() => Session.Failed(error, opening.Engine.Caption.English))))).Bracket());

    private static IO<RenderLoop> Opened(RenderOpening opening)
        => from now in IO.lift(opening.Engine.Clock.GetCurrentInstant)
           let size = opening.Camera.Pixels
           let viewport = opening.Target as RenderTarget.Viewport
           let progress = Atom(new RenderProgress(size, now, Pass: 0, opening.Limit, viewport is { ForCapture: true }))
           let turns = new AsyncAutoResetEvent()
           let frame = RenderFrame.Of(opening.Window)
           from sized in when(opening.Window.Size() != size, IO.lift(() => opening.Window.SetSize(size))).As()
           from channels in ChannelPlan.Applied(frame, opening.Engine.RenderChannels, opening.Engine.InitialChannel.Filter(_ => viewport is null), opening.Engine.HostWireframe && viewport is null)
           from scene in SceneQueue.Of(
               new QueueSource.Document(opening.Document, opening.View, Optional(viewport).Bind(static shown => shown.Attributes)) { Frame = opening.Frame },
               viewport is null ? opening.Engine.Scene : opening.Engine.Viewport.Map(static mode => mode.Scene).IfNone(QueuePolicy.Viewport) with { NotifyChanges = !viewport.ForCapture },
               Some(IO.lift(turns.Set)))
           from world in scene.World
           from work in opening.Engine.Open(new EngineStart(opening.Document, opening.Target, opening.Camera, frame, channels, scene) {
               Status = text => progress.SwapIO(held => held with { Status = Conversions.Present(text) }).Bind(opening.Shown),
               Restart = progress.SwapIO(held => held.Restarted(opening.Engine.Clock.GetCurrentInstant())).Map(unit) >> IO.lift(turns.Set),
           })
           from valid in IO.lift(work.Valid)
           from limited in progress.SwapIO(held => held with { Limit = held.Limit || work.Passes })
           from gated in unless(work.Effects is EffectGate.Always,
               use(() => new EffectControl(progress, work.Effects)).Bind(control => IO.lift(() => opening.Window.RegisterPostEffectExecutionControl(control)))).As()
           select new RenderLoop(opening, frame, scene, work, progress, turns);

    // --- [CONTROL]

    internal IO<Unit> Change(Func<RenderProgress, Instant, RenderProgress> change)
        => from now in IO.lift(_opening.Engine.Clock.GetCurrentInstant)
           from prior in _progress.ValueIO
           from next in _progress.SwapIO(held => change(held, now))
           from held in when(prior.PausedAt.IsSome != next.PausedAt.IsSome, _work.Paused.Map(paused => paused(next.PausedAt.IsSome)).IfNone(unitIO)).As()
           from woken in IO.lift(_turns.Set)
           from shown in _opening.Shown(next)
           select unit;

    // --- [PASSES]

    private IO<Unit> Rendered
        => Monad.recur(_first, Turn).As()
            | @catch(static error => !error.Is(Errors.Cancelled), error => Change((held, _) => held with { Failed = true, Status = Some(error.Message) }) >> IO.fail<Unit>(error));

    private K<IO, Next<PassState, Unit>> Turn(PassState state)
        => (from held in _progress.ValueIO
            from changes in held.Locked ? IO.pure(SceneChanges.None) : _scene.Take
            from progress in changes.IsEmpty ? IO.pure(held) : Disturbed(held)
            from camera in IO.lift(progress.Size is { Width: > 0, Height: > 0 } size ? Seen(changes).IfNone(state.Camera).Sized(size) : state.Camera)
            let next = state.After(changes, camera, progress, _opening.Engine.KeepsHistory)
            from turned in progress switch {
                { Rests: false } => Drawn(next, progress),
                { Completed: true } when _opening.Target is RenderTarget.Window => IO.pure(Next.Done<PassState, Unit>(unit)),
                _ => Woken.Map(_ => Next.Loop<PassState, Unit>(next)),
            }
            select turned).Bracket();

    private Option<CameraView> Seen(SceneChanges changes) => changes.View.Filter(_ => _opening.Target is RenderTarget.Viewport { ForCapture: false });

    private IO<RenderProgress> Disturbed(RenderProgress held)
        => held.PausedAt.IsSome
            ? Change(static (paused, now) => paused.Changed(now)).Bind(_ => _progress.ValueIO)
            : IO.lift(_opening.Engine.Clock.GetCurrentInstant).Bind(now => _progress.SwapIO(running => running.Changed(now)));

    private IO<Unit> Woken => IO.liftAsync(environment => _turns.WaitAsync(environment.Token).ToUnit());

    private IO<Unit> Resumed
        => _progress.ValueIO.Bind(held => held.PausedAt.IsSome && (held.Locked || !_scene.HasChanges) ? Woken.Map(static _ => false) : IO.pure(value: true))
            .RepeatUntil(static resumed => resumed).Map(unit);

    private IO<Next<PassState, Unit>> Drawn(PassState state, RenderProgress progress)
        => from sized in when(_opening.Window.Size() != progress.Size, IO.lift(() => _opening.Window.SetSize(progress.Size))).As()
           let areas = RenderPass.Areas(progress.Size, _work.Area)
           let pass = state.Pass(progress.Pass)
           from outcome in areas.Index().FoldWhileM(Option<PassOutcome>.None, (_, row) => Filled(pass.In(row.Item), progress.Restarts, (row.Index + 1d) / areas.Count))
           from shown in outcome.Traverse(finished => _progress.SwapIO(held => held.Restarts == progress.Restarts ? held.Passed(finished, state.Frame) : held)
               .Bind(_opening.Shown)).As()
           select Next.Loop<PassState, Unit>(outcome.IsSome ? state.Drawn : state);

    private IO<Next<Option<PassOutcome>, Option<PassOutcome>>> Filled(RenderPass pass, int restarts, double portion)
        => from resumed in Resumed
           from progress in _progress.ValueIO
           from next in pass.Opens || progress.Restarts == restarts
               ? Painted(pass, portion).Map(static outcome => Next.Loop<Option<PassOutcome>, Option<PassOutcome>>(Some(outcome)))
               : IO.pure(Next.Done<Option<PassOutcome>, Option<PassOutcome>>(None))
           select next;

    private IO<PassOutcome> Painted(RenderPass pass, double portion)
        => from outcome in _work.Pass(pass)
           from published in unless(_opening.Target is RenderTarget.Viewport, Published(pass.Area, portion)).As()
           select outcome;

    private IO<Unit> Published(Rectangle area, double portion)
        => from invalidated in _frame.Invalidate(Some(area))
           from progress in _progress.SwapIO(held => held with { Portion = portion })
           from shown in _opening.Shown(progress)
           select unit;
}
