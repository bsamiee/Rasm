using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.Input.Custom;

namespace Rasm.Grasshopper.Parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GripTool {
    public static IO<bool> Edit(RhinoDoc model, AbstractParameter parameter)
        => (from document in IO.lift(() => Conversions.Required(parameter.Document, subject: parameter.InstanceId))
            from writable in IO.lift(() => Fault.Unless(parameter is IDeclaredParameter { CanDrag: true }, RhinoReason.Unwritable, parameter.InstanceId))
            from shown in IO.lift(() => Fault.Unless(Visible(document, parameter), RhinoReason.Unavailable, parameter.InstanceId))
            from started in IO.lift(() => Fault.Unless(Active(model) && Editor.BeginRhinoGetter(model), RhinoReason.Declined, model.RuntimeSerialNumber))
            from picked in Select(model, document, parameter)
            from changed in picked.Drag.Edit(model, picked.Viewport)
            select changed).OnMainThread;

    private static IO<(Guid Viewport, IGripDrag Drag)> Select(RhinoDoc model, Document document, AbstractParameter parameter)
        => from scope in IO.env
           from hovered in atomIO(Option<(Guid Viewport, uint Projection, DragHit Hit)>.None)
           let point = new PointRequest {
               Guide = new Guide { Permits = GuidePermits.None },
               Handlers = [
                   PointHandler.MouseMove(args => IO.lift(() => Hit(args.Viewport, args.WindowPoint, document, parameter, scope.Token)
                       .Map(hit => (args.Viewport.Id, args.Viewport.ChangeCounter, hit))).Bind(hit => hovered.SwapIO(_ => hit)).Map(unit)),
                   PointHandler.DynamicDraw(args => IO.lift(() => hovered.Value
                       .Filter(held => held.Viewport == args.Viewport.Id && held.Projection == args.Viewport.ChangeCounter
                           && held.Hit.Tag is IGripDrag { Current: true })
                       .Iter(held => Draw(args.Display, held.Hit)))),
               ],
           }
           from picked in Monad.recur(unit, _ =>
               from ready in IO.lift(() => Fault.Unless(Visible(document, parameter) && Active(model), RhinoReason.Unavailable, parameter.InstanceId))
               from cleared in hovered.SwapIO(static _ => None)
               from selected in (Prompt.Of("Choose a grip", new WindowRequest(WindowShape.Point) { Point = point }, pick => Picked(model, document, parameter, pick, scope.Token)) with { TransparentCommands = false }).Ask(model)
               select selected.Match(
                   Some: Next.Done<Unit, (Guid Viewport, IGripDrag Drag)>,
                   None: static () => Next.Loop<Unit, (Guid Viewport, IGripDrag Drag)>(unit))).As()
           select picked;

    private static IO<Option<(Guid Viewport, IGripDrag Drag)>> Picked(RhinoDoc model, Document document, AbstractParameter parameter, WindowPick pick, CancellationToken token)
        => pick.At.Match(
            Left: client => pick.View.Match(
                Some: view => Viewports.With(model, view.Viewport, row => IO.lift(() => Hit(row.Viewport, client, document, parameter, token)
                    .Bind(hit => Optional(hit.Tag as IGripDrag)).Map(drag => (Viewport: row.Viewport.Id, Drag: drag)))),
                None: static () => IO.pure(Option<(Guid Viewport, IGripDrag Drag)>.None)),
            Right: static _ => IO.pure(Option<(Guid Viewport, IGripDrag Drag)>.None));

    private static Option<DragHit> Hit(RhinoViewport viewport, System.Drawing.Point point, Document document, AbstractParameter owner, CancellationToken token)
        => viewport.GetFrustumLine(point.X, point.Y, out Line line)
            && document.Objects.ShootRay(new DragRay(viewport, line, DragPickingMode.SubObject), token, out DragHit? hit)
            && hit is { Tag: IGripDrag { Current: true } } && ReferenceEquals(hit.Object, owner) ? Some(hit) : None;

    internal static IO<bool> Move(RhinoDoc model, Guid viewport, Point3d anchor, PointRequest request, Option<Func<PointMove, Widget>> preview, Func<Point3d, IO<bool>> accept) {
        ViewportTarget target = new ViewportTarget.Id(viewport);
        return (Prompt.Of("Move grip", request with {
            Base = Some(anchor),
            Preview = (preview || request.Preview).Map<Func<PointMove, Widget>>(draw =>
                sample => sample.View.Viewport == target ? draw(sample) : Widget.Empty),
        }, pick => IO.lift(() => Fault.Unless(Active(model) && pick.View.Exists(view => view.Viewport == target), RhinoReason.Mismatched, viewport))
            .Bind(_ => accept(pick.Point).OnMainThread)) with { TransparentCommands = false }).Ask(model);
    }

    private static bool Active(RhinoDoc model) => RhinoDoc.ActiveDoc?.RuntimeSerialNumber == model.RuntimeSerialNumber;

    private static bool Visible(Document document, AbstractParameter owner)
        => ReferenceEquals(document, owner.Document)
            && document.Display is { DrawWires: true } display
            && DocumentVisibility.IsDrawn(owner.FoundingObject, display)
            && (ReferenceEquals(owner.FoundingObject, owner)
                || (owner is { Activity: ObjectActivity.Enabled, Display: ObjectDisplay.Visible }
                    && (owner.Kind is not Kind.Input
                        || owner.FoundingObject is not ModularComponent modular
                        || modular.ModularInputs.IsVisible(modular.Parameters.IndexOfInput(owner)))));

    private static Unit Draw(DisplayPipeline pipeline, DragHit hit) {
        System.Drawing.Color feedback = AppearanceSettings.FeedbackColor;
        System.Drawing.Color active = AppearanceSettings.SelectedObjectColor;
        DisplayPen guide = new() { Color = feedback, Thickness = 2f, PatternLengthInWorldUnits = false };
        guide.SetPattern([5f, 10f]);
        pipeline.PushDepthTesting(enable: false);
        try {
            _ = Optional(hit.HintingCurves).Iter(curves => toSeq(curves).Iter(curve => pipeline.DrawCurve(curve, guide)));
            _ = Optional(hit.ActiveCurves).Iter(curves => toSeq(curves).Iter(curve => pipeline.DrawCurve(curve, active, 4)));
            _ = Optional(hit.SmallPoints).Iter(points => pipeline.DrawPoints(points, PointStyle.RoundControlPoint, 3f, feedback));
            _ = Optional(hit.LargePoints).Iter(points => pipeline.DrawPoints(points, PointStyle.RoundActivePoint, 5f, active));
            return unit;
        } finally {
            pipeline.PopDepthTesting();
        }
    }
}
