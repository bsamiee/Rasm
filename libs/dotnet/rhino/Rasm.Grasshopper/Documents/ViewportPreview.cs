using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.Grasshopper.Documents;

public static class ViewportPreview {
    private static readonly Func<Type, bool> s_draws = memoUnsafe(static (Type type) => type.IsReimplemented(typeof(ActiveObject), "PopulateDisplay"));

    public static IO<Option<BoundingBox>> Bounds(Document document, RhinoDoc model, Guid viewport, bool selectedOnly = false)
        => IO.lift(() => Fault.Unless(Visible(document, model), RhinoReason.Unavailable, viewport)).OnMainThread
            >> BoundsOf(document, model, viewport, selectedOnly).Map(Conversions.Present);

    public static IO<Seq<Guid>> Frame(Document document, RhinoDoc model, ViewportSet targets, bool selectedOnly = false)
        => IO.lift(() => Fault.Unless(Visible(document, model), RhinoReason.Unavailable, document.Identity)).OnMainThread
            >> Viewports.Edit(model, targets, viewport =>
                from space in IO.lift(() => Fault.Unless(Viewports.SpaceIn(Some(viewport)) == Space.Model, RhinoReason.Unsupported, viewport.Id))
                from box in BoundsOf(document, model, viewport.Id, selectedOnly)
                from valid in IO.lift(Fault.Unless(box.IsValid, RhinoReason.Nothing, viewport.Id))
                from framed in box.Diagonal.IsTiny()
                    ? IO.lift(() => viewport.SetCameraTarget(box.Center, updateCameraLocation: true))
                    : Calls.Accepted(() => viewport.ZoomBoundingBox(box))
                select unit, new Redraw.AllViews(Deferred: true));

    public static IO<ViewportRef> Present(
        Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, TimeSpan timeout)
        => from valid in IO.lift(() => Fault.Unless(timeout > TimeSpan.Zero, RhinoReason.OutOfRange, timeout))
           from accepted in IO.lift(solution.Valid)
           from view in Viewports.Resolve(model, target)
           from drawn in Drawn(document, accepted.Id, model, view, timeout)
           select view;

    public static IO<ViewportRef> Present(
        Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, NodaTime.Duration timeout)
        => Present(document, solution, model, target, timeout.ToTimeSpan());

    public static IO<ViewportRef> Present(
        Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, CameraView camera, TimeSpan timeout, bool record = false)
        => CameraPlayer.Show(model, target, camera, record) >> Present(document, solution, model, target, timeout);

    public static IO<ViewportRef> Present(
        Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, CameraView camera, NodaTime.Duration timeout, bool record = false)
        => Present(document, solution, model, target, camera, timeout.ToTimeSpan(), record);

    public static IO<ViewportRef> Present(
        Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, AnimationFrame frame, CameraTrack track, TimeSpan timeout, bool record = false)
        => IO.lift(() => frame.Camera(track)).Bind(camera => Present(document, solution, model, target, camera, timeout, record));

    public static IO<ViewportRef> Present(
        Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, AnimationFrame frame, CameraTrack track, NodaTime.Duration timeout, bool record = false)
        => Present(document, solution, model, target, frame, track, timeout.ToTimeSpan(), record);

    private static IO<Unit> Drawn(Document document, SolutionId solution, RhinoDoc model, ViewportRef view, TimeSpan timeout)
        => (from visible in IO.lift(() => Active(document, solution, model)).OnMainThread
            from reached in IO.lift(static () => new TaskCompletionSource<Fin<Unit>>(TaskCreationOptions.RunContinuationsAsynchronously))
            let viewport = view.Id
            let viewSerial = view.View.RuntimeSerialNumber
            let serial = model.RuntimeSerialNumber
            from observed in HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.DrawForeground += handler,
                    static handler => DisplayPipeline.DrawForeground -= handler)
                .Choose(args => Conversions.Present(args.RhinoDoc is { } owner && owner.RuntimeSerialNumber == serial
                    && args.Viewport.Id == viewport && !args.Display.IsDynamicDisplay && !args.Display.IsInViewCapture && !args.Display.IsPrinting
                    && Ready(document, serial), unit))
                .Subscribe(_ => ignore(reached.TrySetResult(Active(document, solution, model))))
            from closed in DocumentEvents.Closing.In(model).Signal()
                .Subscribe(_ => ignore(reached.TrySetResult(Fault.Of(RhinoReason.Unavailable, (serial, viewport)))))
            from destroyed in HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler)
                .Choose(args => Conversions.Present(args.View.RuntimeSerialNumber == viewSerial, unit))
                .Subscribe(_ => ignore(reached.TrySetResult(Fault.Of(RhinoReason.Unavailable, (serial, viewport)))))
            from changed in HostEvent.Of<DocumentStateEventArgs>(handler => document.StateChanged += handler, handler => document.StateChanged -= handler)
                .Choose(args => Conversions.Present(args.NewState is not DocumentState.Active, unit))
                .Subscribe(_ => ignore(reached.TrySetResult(Fault.Of(RhinoReason.Unavailable, (solution, viewport)))))
            from queued in MainLoop.Idle.Choose(_ => Some(Active(document, solution, model).Map(_ => Ready(document, serial))))
                .Distinct(static _ => unit, static state => state)
                .Subscribe(next => ignore(next.Match(
                    Succ: ready => ready ? fun(view.View.Redraw)() : unit,
                    Fail: error => ignore(reached.TrySetResult(error)))))
            from presented in Session.Waited(async token => {
                using CancellationTokenSource timer = new();
                Task delay = Task.Delay(timeout, timer.Token);
                Task finished = await Task.WhenAny(reached.Task, delay).WaitAsync(token).ConfigureAwait(false);
                await timer.CancelAsync().ConfigureAwait(false);
                return ReferenceEquals(finished, reached.Task)
                    ? await reached.Task.ConfigureAwait(false)
                    : Fault.Of(RhinoReason.Unfinished, (solution, serial, viewport));
            })
            from accepted in IO.lift(presented)
            select unit).Bracket().OnMainThread;

    private static IO<BoundingBox> BoundsOf(Document document, RhinoDoc model, Guid viewport, bool selectedOnly)
        => toSeq(document.Objects.DisplayableObjects())
            .Filter(owner => WidgetPreview.IsDrawn(owner, document.Display) && (!selectedOnly || owner.Selected))
            .FoldM(BoundingBox.Empty, (bounds, owner) => (owner is Component component and IDeclaredHost declared
                ? toSeq(declared.Host.Widgets.Values).FoldM(
                    toSeq(component.DisplayParameters).Fold(component.DisplayCache?.Clipping ?? BoundingBox.Empty,
                        static (box, parameter) => BoundingBox.Union(box, parameter.DisplayBounds())),
                    (current, widget) => widget.BoundsIn(model, viewport).Map(next => BoundingBox.Union(current, next)))
                : IO.pure(owner.DisplayBounds())).Map(next => BoundingBox.Union(bounds, next)));

    private static Fin<Unit> Active(Document document, SolutionId solution, RhinoDoc model)
        => from current in Fault.Unless(document.Solution.State.RelevantId == solution, RhinoReason.Mismatched, solution)
           from active in Fault.Unless(Visible(document, model), RhinoReason.Unavailable, solution)
           select unit;

    private static bool Visible(Document document, RhinoDoc model)
        => document.State is DocumentState.Active && document.Display is { Enabled: true }
            && (document.Display.DrawWires || document.Display.DrawMeshes) && !model.IsHeadless;

    private static bool Ready(Document document, uint model)
        => document.Objects.DisplayableObjects()
            .Where(owner => WidgetPreview.IsDrawn(owner, document.Display))
            .All(owner => owner is not ActiveObject active
                || CacheReady(active)
                && (active is not Component component || component.DisplayParameters.OfType<ActiveObject>().All(CacheReady))
                && (active is not IDeclaredHost declared || declared.Host.PreviewReady(document, active.State.Data, model)));

    private static bool CacheReady(ActiveObject owner)
        => (owner.DisplayCapable, owner.State.Data, owner.DisplayCache) switch {
            (false, _, _) or (_, null, _) => true,
            (true, { } data, { } cache) => cache.Solution == data.Id,
            (_, _, null) => !s_draws(owner.GetType()),
        };
}
