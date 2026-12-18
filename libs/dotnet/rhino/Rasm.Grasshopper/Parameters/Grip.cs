using System.Collections.Generic;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI.Canvas;
using Grasshopper2.Undo;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets;
using Rhino;

namespace Rasm.Grasshopper.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GripPoint<TPart>(TPart Part, Point3d Point) where TPart : notnull {
    public PointKind Kind { get; init; } = PointKind.Active;
}

public abstract record Grip<T> where T : notnull {
    public Option<Func<T, DragRay, Option<Point3d>>> Body { get; init; }

    public Option<Func<T, Seq<Curve>>> Guides { get; init; }

    public Option<Func<T, Seq<Curve>>> Active { get; init; }

    public Option<Func<T, BoundingBox>> Bounds { get; init; }

    internal virtual Seq<Point3d> Handles(T value) => [];

    internal abstract Option<GripMatch<T>> HitPart(T value, DragRay ray);

    internal DragHit? Nearest(
        Parameter<T> parameter, IDragAware owner, Tree<T> tree, DragRay ray, Func<MetaData, bool> hidden, bool transforms, Func<bool> writable) {
        Seq<(Site Site, T Value)> visible = toSeq(tree.EnumerateLeaves())
            .Choose(leaf => Optional(leaf.Pear).Filter(pear => !hidden(pear.Meta)).Map(pear => (leaf.Site, pear.Item)))
            .Strict();
        Option<(Site Site, T Value, GripMatch<T> Match)> nearest = visible
            .Choose(row => Hit(row.Value, ray, transforms).Map(target => (row.Site, row.Value, Match: target)))
            .Fold(Option<(Site Site, T Value, GripMatch<T> Match)>.None, static (known, next) =>
                known.Exists(current => !next.Match.CloserThan(current.Match)) ? known : Some(next));
        return nearest.Filter(_ => ReferenceEquals(tree, parameter.PersistentData)).Bind(found =>
            Try.lift(() => ray.CreateHitAt(owner, found.Match.Point, found.Site, found.Match.Kind)).Run()
                .Match(Succ: created => Optional(created).Filter(hit => ReferenceEquals(hit.Tree, tree)).Map(hit => {
                    hit.Tag = found.Match.Edit.Map(edit => new GripDrag<T>(parameter, tree, hit.Site, hit.PointOnShape, edit, writable)).ValueUnsafe();
                    Seq<Point3d> hints = ray.PickMode is DragPickingMode.AllObjects
                        ? visible.Bind(row => Handles(row.Value)).Filter(point => !point.Equals(found.Match.Point))
                        : found.Match.Hints;
                    hit.AddPoints(PointKind.Hinting, [.. hints]);
                    Seq<Curve> guideCurves = Guides.Map(guides => guides(found.Value)).IfNone([]) + found.Match.GuideCurves;
                    hit.AddCurves(PointKind.Hinting, [.. guideCurves]);
                    Seq<Curve> activeCurves = ray.PickMode is DragPickingMode.AllObjects
                        ? Active.Map(curves => visible.Bind(row => curves(row.Value))).IfNone([])
                        : Active.Map(curves => curves(found.Value)).IfNone([]) + found.Match.ActiveCurves;
                    hit.AddCurves(PointKind.Active, [.. activeCurves]);
                    return hit;
                }), Fail: error => ReferenceEquals(tree, parameter.PersistentData)
                    ? Session.Failed(error).Return(Option<DragHit>.None) : None)).ValueUnsafe();
    }

    private Option<GripMatch<T>> Hit(T value, DragRay ray, bool transforms)
        => ray.PickMode is DragPickingMode.AllObjects && !transforms ? None
            : HitPart(value, ray).Map(match => ray.PickMode is DragPickingMode.AllObjects ? match with { Edit = None } : match)
               || Body.Filter(_ => transforms).Bind(body => body(value, ray))
                   .Bind(point => GripMatch<T>.At(ray, point, ray.CurveRadius, PointKind.None))
                   .Map(match => ray.PickMode is DragPickingMode.SubObject
                       ? match with { Edit = Some(new GripChange<T>(point => Translated(value, point - match.Point), static () => new PointRequest(), None)) }
                       : match);

    private static Fin<T> Translated(T value, Vector3d motion)
        => TypeAssistantServer.Transform(value, Transform.Translation(motion), out object? changed) && changed is T next
            ? next : Fault.Of(RhinoReason.Declined, typeof(T));
}

public sealed record Grip<T, TPart>(
    Func<T, Seq<GripPoint<TPart>>> Points,
    Func<T, TPart, Point3d, Fin<T>> Move) : Grip<T> where T : notnull where TPart : notnull {
    public Option<Func<T, GripPoint<TPart>, PointRequest>> Request { get; init; }
    public Option<Func<T, TPart, Widget>> Preview { get; init; }
    public Option<Func<T, TPart, Seq<Curve>>> PartGuides { get; init; }
    public Option<Func<T, TPart, Seq<Curve>>> PartActive { get; init; }

    internal override Seq<Point3d> Handles(T value) => Points(value).Map(static grip => grip.Point).Filter(static point => point.IsValid).Strict();

    internal override Option<GripMatch<T>> HitPart(T value, DragRay ray) {
        Seq<GripPoint<TPart>> points = Points(value).Strict();
        return points.Choose(grip => GripMatch<T>.At(ray, grip.Point, ray.PointRadius, grip.Kind).Map(match => (Grip: grip, Match: match)))
            .Fold(Option<(GripPoint<TPart> Grip, GripMatch<T> Match)>.None, static (known, next) =>
                known.Exists(current => !next.Match.CloserThan(current.Match)) ? known : Some(next))
            .Map(found => found.Match with {
                Hints = points.Filter(grip => grip.Point.IsValid && !grip.Point.Equals(found.Grip.Point)).Map(static grip => grip.Point),
                GuideCurves = PartGuides.Map(guides => guides(value, found.Grip.Part)).IfNone([]),
                ActiveCurves = PartActive.Map(active => active(value, found.Grip.Part)).IfNone([]),
                Edit = Some(new GripChange<T>(point => Move(value, found.Grip.Part, point),
                    () => Request.Map(request => request(value, found.Grip)).IfNone(static () => new PointRequest()),
                    Preview.Map<Func<T, Widget>>(preview => proposed => preview(proposed, found.Grip.Part)))),
            });
    }
}

internal sealed record GripChange<T>(Func<Point3d, Fin<T>> Move, Func<PointRequest> Request, Option<Func<T, Widget>> Preview) where T : notnull;

internal readonly record struct GripMatch<T>(Point3d Point, double Depth, double Pixels, PointKind Kind) where T : notnull {
    internal Seq<Point3d> Hints { get; init; }
    internal Seq<Curve> GuideCurves { get; init; }
    internal Seq<Curve> ActiveCurves { get; init; }
    internal Option<GripChange<T>> Edit { get; init; }

    internal bool CloserThan(GripMatch<T> other) => Pixels < other.Pixels || (Pixels == other.Pixels && Depth < other.Depth);

    internal static Option<GripMatch<T>> At(DragRay ray, Point3d point, double radius, PointKind kind)
        => from valid in Conversions.Present(point).Filter(_ => ray.Ray.IsValid)
           let depth = ray.Ray.ClosestParameter(valid)
           where depth is >= 0d and < double.PositiveInfinity && depth <= ray.MaximumParameter
           let distance = ray.PixelDistance(valid, ray.Ray.PointAt(depth))
           where distance is >= 0d and < double.PositiveInfinity && distance <= radius
           select new GripMatch<T>(valid, depth, distance, kind);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal interface IGripSource : IDragAware {
    public bool CanDrag { get; }
}

internal interface IGripDrag {
    public bool Current { get; }

    public IO<bool> Edit(RhinoDoc model, Guid viewport);
}

internal sealed class GripDrag<T>(
    Parameter<T> owner, Tree<T> pressed, Site site, Point3d anchor, GripChange<T> edit, Func<bool> writable) : IGripDrag where T : notnull {
    private readonly Document? _document = owner.Document;
    private Tree<T> _latest = pressed;

    public bool Current => ReferenceEquals(_document, owner.Document) && _document is { State: not (DocumentState.Closing or DocumentState.Closed) }
        && writable() && ReferenceEquals(_latest, owner.PersistentData);

    internal bool Move(Vector3d motion)
        => Current && motion.IsValid && Try.lift(() => Proposed(_latest, anchor + motion)).Run().Match(
            Succ: next => Current && !ReferenceEquals(next, _latest) && fun(() => {
                owner.PersistentData = next;
                _latest = next;
                return true;
            })(),
            Fail: error => (!error.IsExpected && !error.IsCancellation ? Session.Failed(error) : unit).Return(false));

    private Fin<T> ValueAt(Point3d at)
        => Conversions.Required(Optional(pressed.Pears[site]), subject: site)
            .Bind(original => at.Equals(anchor) ? Fin.Succ(original.Item) : edit.Move(at));

    private Fin<Tree<T>> Proposed(Tree<T> current, Point3d at)
        => from valid in Fault.Unless(at.IsValid, RhinoReason.Invalid, at)
           from existing in Conversions.Required(Optional(current.Pears[site]), subject: site)
           from value in ValueAt(at)
           select EqualityComparer<T>.Default.Equals(value, existing.Item) ? current : current.WithSite(site, existing.WithItem(value));

    public IO<bool> Edit(RhinoDoc model, Guid viewport)
        => IO.lift(edit.Request).Bind(request => GripTool.Move(model, viewport, anchor, request,
            edit.Preview.Map<Func<PointMove, Widget>>(draw => move => Current ? ValueAt(move.At).Match(Succ: draw, Fail: static _ => Widget.Empty) : Widget.Empty),
            at => IO.lift(() =>
                from available in Fault.Unless(Current && ReferenceEquals(_latest, pressed), RhinoReason.Declined, (owner.InstanceId, site))
                from next in Proposed(pressed, at)
                from written in ReferenceEquals(pressed, next)
                    ? Fin.Succ(unit) : ParameterValue.Edit(owner, before => ReferenceEquals(before, pressed) && Current
                        ? Fin.Succ(next) : Fault.Of(RhinoReason.Declined, (owner.InstanceId, site)), new VerbNoun("Move", owner.Nomen.Name))
                select !ReferenceEquals(pressed, next))));
}
