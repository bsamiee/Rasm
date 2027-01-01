using System.Collections.Generic;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Widgets;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IGripDrag {
    public bool Current { get; }

    public void Highlight(DisplayPipeline pipeline);

    public IO<bool> Edit(RhinoDoc model, Guid viewport);
}

public sealed record GripPoint<TPart>(TPart Part, Point3d Point) where TPart : notnull {
    public PointKind Kind { get; init; } = PointKind.Active;
}

public abstract record Grip<T> where T : notnull {
    public Option<Func<T, DragRay, Option<Point3d>>> Body { get; init; }
    public Action<DisplayPipeline, DragHit> Highlight { get; init; } = GripTool.Draw;
    public Option<Func<T, Seq<Curve>>> Guides { get; init; }
    public Option<Func<T, Seq<Curve>>> Active { get; init; }
    public Option<Func<T, BoundingBox>> Bounds { get; init; }

    internal abstract DragHit? Nearest<TParameter>(TParameter parameter, DragRay ray, Func<MetaData, bool> hidden) where TParameter : Parameter<T>, IDeclaredParameter;
}

public sealed record Grip<T, TPart>(
    Func<T, Seq<GripPoint<TPart>>> Points,
    Func<T, TPart, Point3d, Fin<T>> Move) : Grip<T> where T : notnull where TPart : notnull {
    private readonly record struct Hit(Point3d Point, double Depth, double Pixels, GripPoint<TPart>? Grip);

    public Option<Func<T, GripPoint<TPart>, PointRequest>> Request { get; init; }
    public Option<Func<T, TPart, Widget>> Preview { get; init; }
    public Option<Func<T, TPart, Seq<Curve>>> PartGuides { get; init; }
    public Option<Func<T, TPart, Seq<Curve>>> PartActive { get; init; }

    internal override DragHit? Nearest<TParameter>(TParameter parameter, DragRay ray, Func<MetaData, bool> hidden) {
        Tree<T> tree = parameter.PersistentData;
        bool transforms = parameter.TypeAssistant is { ZupportsTransform: true };
        bool all = ray.PickMode is DragPickingMode.AllObjects;
        IEnumerable<(Site Site, T Value, Seq<GripPoint<TPart>> Points)> candidates = tree.EnumerateLeaves().Where(leaf => leaf.Pear is { } pear && !pear.Meta.HasReferenceId() && !hidden(pear.Meta))
            .Select(leaf => (leaf.Site, Value: leaf.Pear.Item, Points: Points(leaf.Pear.Item)));
        IEnumerable<(Site Site, T Value, Seq<GripPoint<TPart>> Points)> visible = all ? toSeq(candidates).AsEnumerable() : candidates;

        return !ray.Ray.IsValid || (all && !transforms) ? null : Closest(visible, row =>
                Closest(row.Points, grip => At(grip.Point, ray.PointRadius, grip)).Map(static found => found.Hit)
                    || Body.Filter(_ => transforms).Bind(body => body(row.Value, ray)).Bind(point => At(point, ray.CurveRadius, grip: null)))
            .Filter(_ => ReferenceEquals(tree, parameter.PersistentData))
            .Bind(found => Try.lift(() => ray.CreateHitAt(parameter, found.Hit.Point, found.Row.Site, found.Hit.Grip?.Kind ?? PointKind.None)).Run()
                .Match(Succ: created => Optional(created).Filter(hit => ReferenceEquals(hit.Tree, tree)).Map(hit => {
                    T value = found.Row.Value;
                    GripPoint<TPart>? grip = found.Hit.Grip;
                    hit.Tag = all ? null : Drag(hit, value, grip);
                    IEnumerable<GripPoint<TPart>> hints = all ? visible.SelectMany(static row => row.Points) : grip is null ? [] : found.Row.Points;
                    hit.AddPoints(PointKind.Hinting, [.. hints.Select(static other => other.Point).Where(point => point.IsValid && !point.Equals(hit.PointOnShape))]);
                    Seq<Curve> guides = Guides.Map(curves => curves(value)).IfNone([])
                        + Optional(grip).Bind(selected => PartGuides.Map(curves => curves(value, selected.Part))).IfNone([]);
                    hit.AddCurves(PointKind.Hinting, [.. guides]);
                    Seq<Curve> active = all ? Active.Map(curves => toSeq(visible.SelectMany(row => curves(row.Value)))).IfNone([])
                        : Active.Map(curves => curves(value)).IfNone([]) + Optional(grip).Bind(selected => PartActive.Map(curves => curves(value, selected.Part))).IfNone([]);
                    hit.AddCurves(PointKind.Active, [.. active]);
                    return hit;
                }), Fail: error => ReferenceEquals(tree, parameter.PersistentData)
                    ? Session.Failed(error).Return(Option<DragHit>.None) : None)).ValueUnsafe();

        static Option<(TRow Row, Hit Hit)> Closest<TRow>(IEnumerable<TRow> rows, Func<TRow, Option<Hit>> test)
            => rows.Select(row => test(row).Map(hit => (Found: Some((Row: row, Hit: hit)), hit.Pixels, hit.Depth))).Somes()
                .DefaultIfEmpty().MinBy(static row => (row.Pixels, row.Depth)).Found;

        GripDrag<T>? Drag(DragHit hit, T value, GripPoint<TPart>? grip)
            => grip switch {
                { } selected => new(parameter, hit, value, Highlight, point => Move(value, selected.Part, point),
                    () => Request.Map(request => request(value, selected)).IfNone(static () => new PointRequest()),
                    Preview.Map<Func<T, Widget>>(preview => proposed => preview(proposed, selected.Part))),
                null when ray.PickMode is DragPickingMode.SubObject => new(parameter, hit, value, Highlight,
                    point => TypeAssistantServer.Transform(value, Transform.Translation(point - hit.PointOnShape), out object? changed) && changed is T next
                        ? next : Fault.Of(RhinoReason.Declined, typeof(T)), static () => new PointRequest(), None),
                null => null,
            };

        Option<Hit> At(Point3d point, double radius, GripPoint<TPart>? grip)
            => from valid in Conversions.Present(point)
               let depth = ray.Ray.ClosestParameter(valid)
               where depth is >= 0d and < double.PositiveInfinity && depth <= ray.MaximumParameter
               let distance = ray.PixelDistance(valid, ray.Ray.PointAt(depth))
               where distance is >= 0d and < double.PositiveInfinity && distance <= radius
               select new Hit(valid, depth, distance, grip);
    }
}

internal sealed class GripDrag<T>(
    Parameter<T> owner, DragHit hit, T original, Action<DisplayPipeline, DragHit> draw,
    Func<Point3d, Fin<T>> move, Func<PointRequest> request, Option<Func<T, Widget>> preview) : IGripDrag where T : notnull {
    private readonly Document? _document = owner.Document;
    private Tree<T> _latest = (Tree<T>)hit.Tree;

    public bool Current => ReferenceEquals(_document, owner.Document) && _document is { State: not (DocumentState.Closing or DocumentState.Closed) }
        && owner is IDeclaredParameter { CanDrag: true } && ReferenceEquals(_latest, owner.PersistentData);

    public void Highlight(DisplayPipeline pipeline) => draw(pipeline, hit);

    internal bool Move(Vector3d motion)
        => Current && motion.IsValid && Try.lift(() => Proposed(_latest, hit.PointOnShape + motion)).Run().Match(
            Succ: next => Current && !ReferenceEquals(next, _latest) && fun(() => {
                owner.PersistentData = next;
                _latest = next;
                return true;
            })(),
            Fail: error => (!error.IsExpected && !error.IsCancellation ? Session.Failed(error) : unit).Return(anything: false));

    private Fin<T> ValueAt(Point3d at) => at.Equals(hit.PointOnShape) ? original : move(at);

    private Fin<Tree<T>> Proposed(Tree<T> current, Point3d at)
        => from valid in Fault.Unless(at.IsValid, RhinoReason.Invalid, at)
           from existing in Conversions.Required(Optional(current.Pears[hit.Site]), subject: hit.Site)
           from value in ValueAt(at)
           select EqualityComparer<T>.Default.Equals(value, existing.Item) ? current : current.WithSite(hit.Site, existing.WithItem(value));

    public IO<bool> Edit(RhinoDoc model, Guid viewport)
        => IO.lift(request).Bind(asked => GripTool.Move(model, viewport, hit.PointOnShape, asked,
            preview.Map<Func<PointPick, Widget>>(widget => pick => Current ? ValueAt(pick.Point).Match(Succ: widget, Fail: static _ => Widget.Empty) : Widget.Empty),
            at => owner.Edit(current => ReferenceEquals(current, hit.Tree) && Current
                ? Proposed(current, at) : Fault.Of(RhinoReason.Declined, (owner.InstanceId, hit.Site)), new VerbNoun("Move", owner.Nomen.Name))));
}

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
           from hovered in atomIO(Option<(Guid Viewport, uint Projection, IGripDrag Drag)>.None)
           let window = new PointRequest { Guide = new Guide { Permits = GuidePermits.None } }
               .OnMouseMove(args => IO.lift(() => Hit(args.Viewport, args.WindowPoint, document, parameter, scope.Token)
                   .Map(hit => (args.Viewport.Id, args.Viewport.ChangeCounter, hit))).Bind(hit => hovered.SwapIO(_ => hit)).Map(unit))
               .OnDynamicDraw(args => IO.lift(() => hovered.Value
                   .Filter(held => held.Viewport == args.Viewport.Id && held.Projection == args.Viewport.ChangeCounter && held.Drag.Current)
                   .Iter(held => held.Drag.Highlight(args.Display))))
               .InWindow
           from picked in Monad.recur(unit, _ =>
               from ready in IO.lift(() => Fault.Unless(Visible(document, parameter) && Active(model), RhinoReason.Unavailable, parameter.InstanceId))
               from cleared in hovered.SwapIO(static _ => None)
               from selected in (Prompt.Of("Choose a grip", window, pick => Picked(model, document, parameter, pick.At, pick.View, scope.Token)) with { TransparentCommands = false }).Ask(model)
               select selected.Match(
                   Some: Next.Done<Unit, (Guid Viewport, IGripDrag Drag)>,
                   None: static () => Next.Loop<Unit, (Guid Viewport, IGripDrag Drag)>(unit))).As()
           select picked;

    private static IO<Option<(Guid Viewport, IGripDrag Drag)>> Picked(
        RhinoDoc model, Document document, AbstractParameter parameter, System.Drawing.Point at, Option<ViewFrame> view, CancellationToken token)
        => view.Match(
            Some: frame => Viewports.With(model, frame.Viewport, row => IO.lift(() => Hit(row.Viewport, at, document, parameter, token)
                .Map(drag => (Viewport: row.Viewport.Id, Drag: drag)))),
            None: static () => IO.pure(Option<(Guid Viewport, IGripDrag Drag)>.None));

    private static Option<IGripDrag> Hit(RhinoViewport viewport, System.Drawing.Point point, Document document, AbstractParameter owner, CancellationToken token)
        => viewport.GetFrustumLine(point.X, point.Y, out Line line)
            && document.Objects.ShootRay(new DragRay(viewport, line, DragPickingMode.SubObject), token, out DragHit? hit)
            && hit is { Tag: IGripDrag { Current: true } drag } && ReferenceEquals(hit.Object, owner) ? Some(drag) : None;

    internal static IO<bool> Move(RhinoDoc model, Guid viewport, Point3d anchor, PointRequest request, Option<Func<PointPick, Widget>> preview, Func<Point3d, IO<bool>> accept) {
        PointRequest asked = request with { Base = Some(anchor) };
        return (Prompt.Of("Move grip", preview.Map(draw => asked.Previewed(sample => sample.View.Exists(view => view.Viewport == viewport) ? draw(sample) : Widget.Empty)).IfNone(asked), pick => IO.lift(() => Fault.Unless(Active(model) && pick.View.Exists(view => view.Viewport == viewport), RhinoReason.Mismatched, viewport))
            .Bind(_ => accept(pick.Point).OnMainThread)) with { TransparentCommands = false }).Ask(model);
    }

    private static bool Active(RhinoDoc model) => RhinoDoc.ActiveDoc?.RuntimeSerialNumber == model.RuntimeSerialNumber;

    private static bool Visible(Document document, AbstractParameter owner)
        => ReferenceEquals(document, owner.Document)
            && document.Display is { DrawWires: true } display
            && ViewportPreview.IsDrawn(owner.FoundingObject, display)
            && (ReferenceEquals(owner.FoundingObject, owner)
                || (owner is { Activity: ObjectActivity.Enabled, Display: ObjectDisplay.Visible }
                    && (owner.Kind is not Kind.Input
                        || owner.FoundingObject is not ModularComponent modular
                        || modular.ModularInputs.IsVisible(modular.Parameters.IndexOfInput(owner)))));

    internal static void Draw(DisplayPipeline pipeline, DragHit hit) {
        System.Drawing.Color feedback = AppearanceSettings.FeedbackColor;
        System.Drawing.Color active = AppearanceSettings.SelectedObjectColor;
        DisplayPen guide = new() { Color = feedback, Thickness = 2f, PatternLengthInWorldUnits = false };
        guide.SetPattern([5f, 10f]);
        _ = new DrawState { DepthTesting = false, DepthWriting = false }.Around(display => {
            _ = Optional(hit.HintingCurves).Iter(curves => toSeq(curves).Iter(curve => display.DrawCurve(curve, guide)));
            _ = Optional(hit.ActiveCurves).Iter(curves => toSeq(curves).Iter(curve => display.DrawCurve(curve, active, 4)));
            _ = Optional(hit.SmallPoints).Iter(points => display.DrawPoints(points, PointStyle.RoundControlPoint, 3f, feedback));
            return Optional(hit.LargePoints).Iter(points => display.DrawPoints(points, PointStyle.RoundActivePoint, 5f, active));
        })(pipeline).ThrowIfFail();
    }
}
