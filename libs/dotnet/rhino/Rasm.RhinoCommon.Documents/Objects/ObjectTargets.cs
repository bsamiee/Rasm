using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public enum GripTargets { Excluded, Owners, Grips }

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class WindowRule {
    public static readonly WindowRule Inside = new(insideRegion: true, crosses: false);
    public static readonly WindowRule Outside = new(insideRegion: false, crosses: false);
    public static readonly WindowRule Crossing = new(insideRegion: true, crosses: true);
    public static readonly WindowRule Disjoint = new(insideRegion: false, crosses: true);

    internal bool InsideRegion { get; }
    internal bool Crosses { get; }
}

// --- [MODELS] --------------------------------------------------------------------------

public readonly union WindowRegion(Seq<Point3d>, ValueTuple<Point2d, Point2d>) {
    internal Seq<RhinoObject> Find(ObjectTable table, RhinoViewport viewport, WindowRule rule, ObjectType filter)
        => Conversions.Rows(this switch {
            Seq<Point3d> region => rule.Crosses
                ? table.FindByCrossingWindowRegion(viewport, region, rule.InsideRegion, filter)
                : table.FindByWindowRegion(viewport, region, rule.InsideRegion, filter),
            ValueTuple<Point2d, Point2d> corners => rule.Crosses
                ? table.FindByCrossingWindowRegion(viewport, corners.Item1, corners.Item2, rule.InsideRegion, filter)
                : table.FindByWindowRegion(viewport, corners.Item1, corners.Item2, rule.InsideRegion, filter),
        });
}

public closed record ObjectTarget {

    // --- [CASES]

    public sealed record All(params Seq<ObjectEnumeratorSettings> Settings) : ObjectTarget {
        public static All Every(ObjectType types, Option<int> layer = default)
            => new(Seq(a: false, b: true).Map(definition => new ObjectEnumeratorSettings {
                ObjectTypeFilter = types,
                ReferenceObjects = true,
                IncludeLights = types.HasFlag(ObjectType.Light),
                IncludeMarkups = !definition,
                LayerIndexFilter = Conversions.Unset(layer),
                NormalObjects = !definition,
                LockedObjects = !definition,
                HiddenObjects = !definition,
                IdefObjects = definition,
            }));
    }

    public sealed record Selected(GripTargets Grips = GripTargets.Excluded) : ObjectTarget;

    public sealed record Ids(Seq<Guid> Values) : ObjectTarget;

    public sealed record Serials(Seq<uint> Values) : ObjectTarget;

    public sealed record On(Seq<ComponentRef<Layer>> Layers) : ObjectTarget;

    public sealed record Lookup(Func<ObjectTable, IEnumerable<RhinoObject>> Find) : ObjectTarget;

    public sealed record Bounded(ObjectEnumeratorSettings Settings, Func<BoundingBox, bool> Predicate) : ObjectTarget;

    public sealed record Window(RhinoViewport Viewport, WindowRegion Region, WindowRule Rule, ObjectType Filter) : ObjectTarget;

    public sealed record Named(NamedEntry Entry) : ObjectTarget;

    public sealed record Definition(Guid Id) : ObjectTarget;

    // --- [RESOLUTION]

    public IO<Seq<RhinoObject>> In(RhinoDoc doc)
        => (this switch {
            All all => IO.lift(() => toSeq(all.Settings.Bind(settings => Conversions.Rows(doc.Objects.GetObjectList(settings))).DistinctBy(static found => found.Id)).Strict()),
            Selected selected => IO.lift(() => toSeq(Conversions.Rows(doc.Objects.GetSelectedObjects(includeLights: true, includeGrips: selected.Grips != GripTargets.Excluded))
                .Choose(found => found switch {
                    GripObject grip when selected.Grips == GripTargets.Owners => Optional(grip.Owner),
                    _ => Some(found),
                })
                .DistinctBy(static found => found.Id)).Strict()),
            Ids ids => IO.lift(() => Located(ids.Values, doc.Objects.FindId)),
            Serials serials => IO.lift(() => Located(serials.Values, doc.Objects.Find)),
            On on => on.Layers.MapM(address => Layers.Table.Find(doc, address))
                .Bind(layers => new All(layers.Map(static layer => layer.Index).Distinct()
                    .Bind(static index => All.Every(ObjectType.AnyObject, Some(index)).Settings)).In(doc)),
            Lookup lookup => IO.lift(() => Conversions.Rows(lookup.Find(doc.Objects))),
            Bounded bounded => IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(bounded.Settings))
                .Filter(found => RhinoObject.GetTightBoundingBox([found], out BoundingBox box) && bounded.Predicate(box))
                .Strict()),
            Window window => Selection.Read(doc).Bind(held => (Selection.Empty.Select(doc, SelectionChange.Replaced)
                    >> IO.lift(() => window.Region.Find(doc.Objects, window.Viewport, window.Rule, window.Filter)))
                .Ensuring(held.Select(doc, SelectionChange.Replaced))),
            Named named => IO.lift(() => named.Entry.Table.Members.ToFin(Fault.Of(RhinoReason.Unsupported, named.Entry.Table.GetType())))
                .Bind(members => members(doc, named.Entry))
                .Bind(ids => IO.lift(() => Located(ids, doc.Objects.FindId))),
            Definition definition => IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(definition.Id, ignoreDeletedInstanceDefinitions: true), subject: definition.Id)
                .Map(static found => Conversions.Rows(found.GetObjects()))),
        }).OnMainThread;

    public static IO<(TObject Object, TGeometry Geometry)> Resolve<TObject, TGeometry>(RhinoDoc doc, Guid id) where TObject : RhinoObject where TGeometry : GeometryBase
        => IO.lift(() =>
            from found in Conversions.Required(doc.Objects.FindId(id), subject: id)
            from typed in Conversions.Cast<TObject>(found, id)
            from geometry in Conversions.Required(typed.Geometry, subject: id)
            from shaped in Conversions.Cast<TGeometry>(geometry, id)
            select (typed, shaped)).OnMainThread;

    // --- [WRITES]

    public IO<Seq<Guid>> Each(RhinoDoc doc, Func<RhinoObject, bool> call)
        => In(doc).Bind(found => IO.lift(() => Products.Each(
                found.Map(static held => (held.Id, Object: held)).Strict(),
                (target, index) => Fault.Unless(call(target.Object), RhinoReason.Declined, target.Id, index).Map(_ => target.Id))))
            .OnMainThread;

    private static Fin<Seq<RhinoObject>> Located<TKey>(Seq<TKey> keys, Func<TKey, RhinoObject?> find)
        where TKey : notnull {
        Func<TKey, Option<RhinoObject>> lookup = memoUnsafe((TKey key) => Optional(find(key)));
        return Products.Each(keys, (key, index) => Conversions.Required(lookup(key), index, key));
    }
}

public sealed record GeometryPair(GeometryBase Geometry, Option<ObjectAttributes> Attributes) {
    public static IO<T> WithAttributes<T>(Func<ObjectAttributes> defaults, Option<ObjectAttributes> attributes, Func<ObjectAttributes, IO<T>> body)
        => attributes.Match(Some: body, None: () => use(defaults).Bind(body).Bracket());

    public static IO<T> WithAttributes<T>(
        Func<ObjectAttributes> defaults, Seq<GeometryPair> members, Func<Seq<GeometryBase>, Seq<ObjectAttributes>, IO<T>> body)
        => members.MapM(member => member.Attributes.Match(Some: IO.pure, None: () => use(defaults)))
            .Bind(rows => body(members.Map(static member => member.Geometry), rows)).Bracket();
}

public sealed record PickCapture(
    Guid ObjectId,
    Option<ComponentIndex> GeometryComponentIndex,
    SelectionMethod SelectionMethod,
    Option<Point3d> SelectionPoint,
    Option<double> CurveParameter,
    Option<(double U, double V)> SurfaceParameter,
    Option<Guid> Viewport) {
    public static IO<PickCapture> Of(ObjRef reference)
        => IO.lift(reference.SelectionMethod).Map(method => new PickCapture(
            reference.ObjectId,
            Conversions.Present(reference.GeometryComponentIndex),
            method,
            Conversions.Present(reference.SelectionPoint()),
            method is SelectionMethod.MousePick && reference.CurveParameter(out double t) is not null ? Conversions.Present(t) : None,
            reference.SurfaceParameter(out double u, out double v) is not null && RhinoMath.IsValidDouble(u) && RhinoMath.IsValidDouble(v) ? Some((u, v)) : None,
            Conversions.Present(reference.SelectionViewDetailSerialNumber()).Bind(serial => Optional(reference.Document.Objects.Find(serial))).Map(static detail => detail.Id)
            || Optional(reference.SelectionView()).Map(static view => view.MainViewport.Id)));
}
