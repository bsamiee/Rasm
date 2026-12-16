using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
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

    public sealed record Selected(bool Grips = false) : ObjectTarget;

    public sealed record Ids(Seq<Guid> Values) : ObjectTarget;

    public sealed record Serials(Seq<uint> Values) : ObjectTarget;

    public sealed record On(Seq<ComponentRef<Layer>> Layers) : ObjectTarget;

    public sealed record Lookup(Func<ObjectTable, IEnumerable<RhinoObject>> Find) : ObjectTarget;

    public sealed record Bounded(ObjectEnumeratorSettings Settings, Func<BoundingBox, bool> Predicate) : ObjectTarget;

    public sealed record Window(RhinoViewport Viewport, Seq<Point3d> Region, bool Inside, bool Crossing, ObjectType Filter) : ObjectTarget;

    public sealed record Named(NamedEntry Entry) : ObjectTarget;

    public sealed record Definition(Guid Id) : ObjectTarget;

    // --- [RESOLUTION]

    public IO<Seq<RhinoObject>> In(RhinoDoc doc)
        => (this switch {
            All all => IO.lift(() => toSeq(all.Settings.Bind(settings => Conversions.Rows(doc.Objects.GetObjectList(settings))).DistinctBy(static found => found.Id)).Strict()),
            Selected selected => IO.lift(() => toSeq(Conversions.Rows(doc.Objects.GetSelectedObjects(includeLights: true, includeGrips: selected.Grips))
                .Choose(static found => found switch {
                    GripObject grip => Optional(grip.Owner),
                    _ => Some(found),
                })
                .DistinctBy(static found => found.Id)).Strict()),
            Ids ids => IO.lift(() => Located(ids.Values, doc.Objects.FindId)),
            Serials serials => IO.lift(() => Located(serials.Values, doc.Objects.Find)),
            On on => on.Layers.MapM(address => Layers.Table.Find(doc, address))
                .Bind(layers => layers.MapM(layer => All.Every(ObjectType.AnyObject, Some(layer.Index)).In(doc)))
                .Map(static found => toSeq(found.Flatten().DistinctBy(static held => held.Id)).Strict()),
            Lookup lookup => IO.lift(() => Conversions.Rows(lookup.Find(doc.Objects))),
            Bounded bounded => IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(bounded.Settings))
                .Filter(found => RhinoObject.GetTightBoundingBox([found], out BoundingBox box) && bounded.Predicate(box))
                .Strict()),
            Window window => Selection.Read(doc).Bind(held => (Selection.Empty.Select(doc, SelectionChange.Replaced)
                    >> IO.lift(() => Conversions.Rows(window.Crossing
                        ? doc.Objects.FindByCrossingWindowRegion(window.Viewport, window.Region, window.Inside, window.Filter)
                        : doc.Objects.FindByWindowRegion(window.Viewport, window.Region, window.Inside, window.Filter))))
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

    public IO<Seq<Guid>> Each(RhinoDoc doc, Func<RhinoObject, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => In(doc).Bind(found => IO.lift(() => Products.Each(
                found.Map(static held => (held.Id, Object: held)),
                (target, index) => Fault.Unless(call(target.Object), RhinoReason.Declined, (member, line), index).Map(_ => target.Id))))
            .OnMainThread;

    private static Fin<Seq<RhinoObject>> Located<TKey>(Seq<TKey> keys, Func<TKey, RhinoObject?> find)
        => Products.Each(keys, (key, index) => Conversions.Required(find(key), index, key));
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
            Conversions.Present(reference.CurveParameter(out double t) is not null && method is SelectionMethod.MousePick, t),
            Conversions.Present(reference.SurfaceParameter(out double u, out double v) is not null, (u, v)),
            Conversions.Present(reference.SelectionViewDetailSerialNumber()).Bind(serial => Optional(reference.Document.Objects.Find(serial))).Map(static detail => detail.Id)
            || Optional(reference.SelectionView()).Map(static view => view.MainViewport.Id)));
}
