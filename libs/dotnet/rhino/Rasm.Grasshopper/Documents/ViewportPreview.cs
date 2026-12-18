using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.Grasshopper.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ViewportPreview {
    public static IO<Seq<Guid>> Frame(Document document, RhinoDoc model, ViewportSet targets, bool selectedOnly = false)
        => Viewports.Edit(model, targets, viewport =>
            from enabled in IO.lift(() => Fault.Unless(Visible(document, model), RhinoReason.Unavailable, viewport.Id))
            from box in toSeq(document.Objects.DisplayableObjects()).Filter(owner =>
                    WidgetPreview.IsDrawn(owner, document.Display) && (!selectedOnly || owner.Selected))
                .FoldM(BoundingBox.Empty, (bounds, owner) => Bounds(owner, model, viewport.Id).Map(next => BoundingBox.Union(bounds, next))).As()
            from valid in IO.lift(Fault.Unless(box.IsValid, RhinoReason.Nothing, viewport.Id))
            from framed in box.Diagonal.IsTiny()
                ? IO.lift(() => viewport.SetCameraTarget(box.Center, updateCameraLocation: true))
                : Calls.Accepted(() => viewport.ZoomBoundingBox(box))
            select unit, new Redraw.AllViews(Deferred: true));

    public static IO<ViewportRef> Present(
        Document document, SolutionReport solution, RhinoDoc model, ViewportTarget target, TimeSpan timeout)
        => from accepted in IO.lift(solution.Valid)
           from view in Viewports.Resolve(model, target).OnMainThread
           from drawn in Drawn(document, accepted.Id, model, view, timeout)
           select view;

    private static IO<Unit> Drawn(Document document, SolutionId solution, RhinoDoc model, ViewportRef view, TimeSpan timeout)
        => (from visible in IO.lift(() => Active(document, solution, model)).OnMainThread
            from reached in IO.lift(static () => new TaskCompletionSource<Fin<Unit>>(TaskCreationOptions.RunContinuationsAsynchronously))
            let viewport = view.Viewport.Id
            let serial = model.RuntimeSerialNumber
            from observed in HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.DrawForeground += handler,
                    static handler => DisplayPipeline.DrawForeground -= handler)
                .Choose(args => Conversions.Present(args.RhinoDoc is { } owner && owner.RuntimeSerialNumber == serial
                    && args.Viewport.Id == viewport && !args.Display.IsDynamicDisplay && !args.Display.IsInViewCapture && !args.Display.IsPrinting, unit))
                .Within(_ => IO.lift(() => {
                    if (Ready(document, serial))
                        ignore(reached.TrySetResult(Active(document, solution, model)));
                }))
            from invalidated in DocumentEvents.Closing.In(model).Signal().Within(_ => IO.lift(() =>
                ignore(reached.TrySetResult(Fault.Of(RhinoReason.Unavailable, (serial, viewport))))))
            from queued in MainLoop.Idle.Choose(_ => Some(Active(document, solution, model).Map(valid => Ready(document, serial))))
                .Distinct(static _ => unit, static state => state).Within(next => next.Match(
                    Succ: ready => ready ? IO.lift(view.View.Redraw) : unitIO,
                    Fail: error => IO.lift(() => ignore(reached.TrySetResult(error)))))
            from presented in Session.Waited(async token => {
                try {
                    return await reached.Task.WaitAsync(timeout, token).ConfigureAwait(false);
                } catch (TimeoutException) {
                    return Fault.Of(RhinoReason.Unfinished, (solution, serial, viewport));
                }
            })
            from accepted in IO.lift(presented)
            select unit).Bracket().OnMainThread;

    private static Fin<Unit> Active(Document document, SolutionId solution, RhinoDoc model)
        => from current in Fault.Unless(document.Solution.State.RelevantId == solution, RhinoReason.Mismatched, solution)
           from active in Fault.Unless(Visible(document, model), RhinoReason.Unavailable, solution)
           select unit;

    private static bool Visible(Document document, RhinoDoc model)
        => document.State is DocumentState.Active && document.Display is { Enabled: true }
            && (document.Display.DrawWires || document.Display.DrawMeshes) && !model.IsHeadless;

    private static IO<BoundingBox> Bounds(IDocumentObject owner, RhinoDoc model, Guid viewport)
        => owner is Component component and IDeclaredHost declared
            ? toSeq(declared.Host.Widgets.Values).FoldM(
                toSeq(component.DisplayParameters).Fold(component.DisplayCache?.Clipping ?? BoundingBox.Empty,
                    static (box, parameter) => BoundingBox.Union(box, parameter.DisplayBounds())),
                (bounds, widget) => widget.BoundsIn(model, viewport).Map(next => BoundingBox.Union(bounds, next))).As()
            : IO.pure(owner.DisplayBounds());

    private static bool Ready(Document document, uint model)
        => document.Objects.DisplayableObjects()
            .Where(owner => WidgetPreview.IsDrawn(owner, document.Display))
            .All(owner => owner is not ActiveObject active
                || CacheReady(active, active is IDeclaredHost or AbstractParameter)
                && (active is not Component component || component.DisplayParameters.OfType<ActiveObject>().All(static parameter => CacheReady(parameter, declared: true)))
                && (active is not IDeclaredHost declared || declared.Host.PreviewReady(document, active.State.Data, model)));

    private static bool CacheReady(ActiveObject owner, bool declared)
        => (owner.DisplayCapable, owner.State.Data, owner.DisplayCache) switch {
            (false, _, _) or (_, null, _) => true,
            (true, { } data, { } cache) => cache.Solution == data.Id,
            (_, _, null) => !declared,
        };
}
