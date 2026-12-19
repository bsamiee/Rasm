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

// --- [MODELS] --------------------------------------------------------------------------

public readonly union WindowRegion(Seq<Point3d>, ValueTuple<Point2d, Point2d>) {
    internal Seq<RhinoObject> Find(ObjectTable table, RhinoViewport viewport, bool inside, bool crossing, ObjectType filter)
        => Conversions.Rows(this switch {
            Seq<Point3d> region => crossing
                ? table.FindByCrossingWindowRegion(viewport, region, inside, filter)
                : table.FindByWindowRegion(viewport, region, inside, filter),
            ValueTuple<Point2d, Point2d> corners => crossing
                ? table.FindByCrossingWindowRegion(viewport, corners.Item1, corners.Item2, inside, filter)
                : table.FindByWindowRegion(viewport, corners.Item1, corners.Item2, inside, filter),
        });
}

public closed record ObjectTarget {

    // --- [CASES]

    public sealed record All(params Seq<ObjectEnumeratorSettings> Settings) : ObjectTarget {
        internal Option<(ObjectType Types, Option<int> Layer)> NativeEvery { get; init; }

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
            })) { NativeEvery = Some((types, layer)) };

        public static All InViewport(RhinoViewport viewport, ObjectType types = ObjectType.AnyObject)
            => new(new ObjectEnumeratorSettings {
                ObjectTypeFilter = types,
                ReferenceObjects = true,
                IncludeLights = types.HasFlag(ObjectType.Light),
                IncludeMarkups = true,
                NormalObjects = true,
                LockedObjects = true,
                HiddenObjects = true,
                ViewportFilter = viewport,
            });

        public static All InSpace(ActiveSpace space, ObjectType types = ObjectType.AnyObject)
            => new(new ObjectEnumeratorSettings {
                ObjectTypeFilter = types,
                ReferenceObjects = true,
                IncludeLights = types.HasFlag(ObjectType.Light),
                IncludeMarkups = true,
                NormalObjects = true,
                LockedObjects = true,
                HiddenObjects = true,
                SpaceFilter = space,
            });

        public static All OfMarkup(Guid markupId)
            => new(new ObjectEnumeratorSettings {
                ReferenceObjects = true,
                IncludeMarkups = true,
                MarkupIdFilter = markupId,
                NormalObjects = true,
                LockedObjects = true,
                HiddenObjects = true,
            });
    }

    public sealed record Selected(GripTargets Grips = GripTargets.Excluded) : ObjectTarget;

    public sealed record Ids(Seq<Guid> Values) : ObjectTarget;

    public sealed record Serials(Seq<uint> Values) : ObjectTarget;

    public sealed record On(Seq<ComponentRef<Layer>> Layers) : ObjectTarget;

    public sealed record Lookup(Func<ObjectTable, IEnumerable<RhinoObject>> Find) : ObjectTarget;

    public sealed record Bounded(ObjectEnumeratorSettings Settings, Func<BoundingBox, bool> Predicate) : ObjectTarget {
        public Option<BoundingBox> CoarseRegion { get; init; }
    }

    public sealed record Window(RhinoViewport Viewport, WindowRegion Region, ObjectType Filter) : ObjectTarget {
        public bool Inside { get; init; } = true;

        public bool Crossing { get; init; }
    }

    public sealed record Named(NamedEntry Entry) : ObjectTarget;

    public sealed record Definition(Guid Id) : ObjectTarget;

    public sealed record InGroup(ComponentRef<Group> Address) : ObjectTarget;

    public sealed record LayerTree(ComponentRef<Layer> Root, bool IncludeRoot = true) : ObjectTarget;

    public sealed record Space(ActiveSpace Value, Option<Guid> Viewport = default) : ObjectTarget;

    public sealed record InMarkup(ComponentRef<Markup> Address) : ObjectTarget;

    public sealed record ClippedBy(Guid ClippingPlaneId) : ObjectTarget;

    public sealed record UserString(string Key, Option<string> Value = default, bool CaseSensitive = true, bool SearchGeometry = false, bool SearchAttributes = true) : ObjectTarget;

    public sealed record WithMaterial(int MaterialIndex) : ObjectTarget;

    public sealed record Union(Seq<ObjectTarget> Targets) : ObjectTarget;

    public sealed record Intersect(Seq<ObjectTarget> Targets) : ObjectTarget;

    public sealed record Except(ObjectTarget Included, ObjectTarget Excluded) : ObjectTarget;

    public sealed record Where(ObjectTarget Source, Func<RhinoObject, bool> Predicate) : ObjectTarget;

    // --- [RESOLUTION]

    public IO<Seq<RhinoObject>> In(RhinoDoc doc)
        => (this switch {
            All all => all.NativeEvery.Filter(_ => Native.Available).Match(
                Some: query => NativeScan(doc, query.Types, query.Layer.Map(static index => Seq(index)).IfNone([])),
                None: () => IO.lift(() => toSeq(all.Settings.Bind(settings => Conversions.Rows(doc.Objects.GetObjectList(settings)))
                    .DistinctBy(static found => found.RuntimeSerialNumber)).Strict())),
            Selected selected => IO.lift(() => toSeq(Conversions.Rows(doc.Objects.GetSelectedObjects(includeLights: true, includeGrips: selected.Grips is not GripTargets.Excluded))
                .Choose(found => found switch {
                    GripObject grip when selected.Grips is GripTargets.Owners => Optional(grip.Owner),
                    _ => Some(found),
                })
                .DistinctBy(static found => found.RuntimeSerialNumber)).Strict()),
            Ids ids => IO.lift(() => Located(ids.Values, doc.Objects.FindId)),
            Serials serials => IO.lift(() => Located(serials.Values, doc.Objects.Find)),
            On on => on.Layers.MapM(address => Layers.Table.Find(doc, address))
                .Bind(layers => ScanLayers(doc, layers.Map(static layer => layer.Index).Distinct().Strict())),
            Lookup lookup => IO.lift(() => Conversions.Rows(lookup.Find(doc.Objects))),
            Bounded bounded => IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(bounded.Settings))
                .Filter(found => {
                    BoundingBox coarse = found.Geometry.GetBoundingBox(accurate: false);
                    return coarse.IsValid
                        && bounded.CoarseRegion.ForAll(region => BoundingBox.Intersection(coarse, region).IsValid)
                        && RhinoObject.GetTightBoundingBox([found], out BoundingBox box)
                        && bounded.Predicate(box);
                })
                .Strict()),
            Window window => Selection.Read(doc).Bind(held => (Selection.Empty.Select(doc, SelectionChange.Replaced)
                    >> IO.lift(() => window.Region.Find(doc.Objects, window.Viewport, window.Inside, window.Crossing, window.Filter)))
                .Ensuring(held.Select(doc, SelectionChange.Replaced))),
            Named named => IO.lift(() => named.Entry.Table.Members.ToFin(Fault.Of(RhinoReason.Unsupported, named.Entry.Table.GetType())))
                .Bind(members => members(doc, named.Entry))
                .Bind(ids => IO.lift(() => Located(ids, doc.Objects.FindId))),
            Definition definition => IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(definition.Id, ignoreDeletedInstanceDefinitions: true), subject: definition.Id)
                .Map(static found => Conversions.Rows(found.GetObjects()))),
            InGroup group => Groups.Find(doc, group.Address).Map(found => Conversions.Rows(doc.Groups.GroupMembers(found.Index))),
            LayerTree tree => Layers.Table.Find(doc, tree.Root).Bind(root => {
                Seq<int> indices = (tree.IncludeRoot ? Seq(root.Index) : Seq<int>())
                    + Conversions.Rows(root.GetChildren(allChildren: true)).Filter(static child => !child.IsDeleted).Map(static child => child.Index);
                return ScanLayers(doc, indices.Distinct().Strict());
            }),
            Space space => IO.lift(() => space.Viewport.Match<Fin<Seq<RhinoObject>>>(
                Some: id => Conversions.Required(RhinoViewport.FromId(id), subject: id).Map(vp => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                    ReferenceObjects = true,
                    IncludeLights = true,
                    IncludeMarkups = true,
                    NormalObjects = true,
                    LockedObjects = true,
                    HiddenObjects = true,
                    SpaceFilter = space.Value,
                    ViewportFilter = vp,
                }))),
                None: () => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                    ReferenceObjects = true,
                    IncludeLights = true,
                    IncludeMarkups = true,
                    NormalObjects = true,
                    LockedObjects = true,
                    HiddenObjects = true,
                    SpaceFilter = space.Value,
                })))),
            InMarkup markup => Markups.Table.Find(doc, markup.Address).Map(found => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                ReferenceObjects = true,
                IncludeMarkups = true,
                MarkupIdFilter = found.Id,
                NormalObjects = true,
                LockedObjects = true,
                HiddenObjects = true,
            }))),
            ClippedBy clipped => IO.lift(() =>
                from found in Conversions.Required(doc.Objects.FindId(clipped.ClippingPlaneId), subject: clipped.ClippingPlaneId)
                from plane in Conversions.Cast<ClippingPlaneObject>(found, clipped.ClippingPlaneId)
                let candidates = Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                    ReferenceObjects = true,
                    NormalObjects = true,
                    LockedObjects = true,
                    HiddenObjects = true,
                }))
                select candidates.Filter(candidate => candidate.Id != plane.Id && plane.ObjectParticipates(candidate.Id)).Strict()),
            UserString query => IO.lift(() => Conversions.Rows(doc.Objects.FindByUserString(
                query.Key, query.Value.IfNone("*"), query.CaseSensitive, query.SearchGeometry, query.SearchAttributes, ObjectType.AnyObject))),
            WithMaterial material => IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                ReferenceObjects = true,
                NormalObjects = true,
                LockedObjects = true,
                HiddenObjects = true,
                MaterialIndexFilter = material.MaterialIndex,
            }))),
            Union union => union.Targets.MapM(target => target.In(doc))
                .Map(static sets => toSeq(sets.Flatten().DistinctBy(static found => found.RuntimeSerialNumber)).Strict()),
            Intersect intersect => intersect.Targets switch {
                { IsEmpty: true } => IO.pure(Seq<RhinoObject>()),
                var targets => targets.MapM(target => target.In(doc)).Map(static sets => {
                    FrozenSet<uint> common = sets.Tail.Fold(
                        sets[0].Map(static found => found.RuntimeSerialNumber).ToFrozenSet(),
                        static (kept, next) => next.Map(static found => found.RuntimeSerialNumber).Filter(kept.Contains).ToFrozenSet());
                    return sets[0].Filter(found => common.Contains(found.RuntimeSerialNumber)).Strict();
                }),
            },
            Except except =>
                from included in except.Included.In(doc)
                from excluded in except.Excluded.In(doc)
                let denied = excluded.Map(static found => found.RuntimeSerialNumber).ToFrozenSet()
                select included.Filter(found => !denied.Contains(found.RuntimeSerialNumber)).Strict(),
            Where where => where.Source.In(doc).Map(rows => rows.Filter(where.Predicate).Strict()),
        }).OnMainThread;

    // --- [QUERIES]

    public IO<int> Count(RhinoDoc doc)
        => (this switch {
            All { Settings.Count: 1 } all => IO.lift(() => doc.Objects.ObjectCount(all.Settings[0])),
            Selected { Grips: GripTargets.Excluded } => IO.lift(() => checked((int)doc.Objects.GetSelectedObjectCount(checkSubObjects: false))),
            All or Selected or Ids or Serials or On or Lookup or Bounded or Window or Named or Definition or InGroup or LayerTree or Space or InMarkup or ClippedBy or UserString
                or WithMaterial or Union or Intersect or Except or Where => In(doc).Map(static found => found.Count),
        }).OnMainThread;

    public IO<bool> Any(RhinoDoc doc)
        => (this switch {
            All { Settings.Count: 1 } all => IO.lift(() => doc.Objects.ObjectCount(all.Settings[0]) > 0),
            Selected { Grips: GripTargets.Excluded } => IO.lift(() => doc.Objects.AnySelectedObjects(out _, out _)),
            All or Selected or Ids or Serials or On or Lookup or Bounded or Window or Named or Definition or InGroup or LayerTree or Space or InMarkup or ClippedBy or UserString
                or WithMaterial or Union or Intersect or Except or Where => In(doc).Map(static found => !found.IsEmpty),
        }).OnMainThread;

    public IO<Seq<Guid>> IdList(RhinoDoc doc)
        => (this is All all
            ? IO.lift(() => toSeq(all.Settings.Bind(settings => toSeq(doc.Objects.GetObjectIdList(settings))).Distinct()).Strict())
            : In(doc).Map(static found => found.Map(static row => row.Id).Strict())).OnMainThread;

    public static IO<(TObject Object, TGeometry Geometry)> Resolve<TObject, TGeometry>(RhinoDoc doc, Guid id) where TObject : RhinoObject where TGeometry : GeometryBase
        => IO.lift(() =>
            from found in Conversions.Required(doc.Objects.FindId(id), subject: id)
            from typed in Conversions.Cast<TObject>(found, id)
            from geometry in Conversions.Required(typed.Geometry, subject: id)
            from shaped in Conversions.Cast<TGeometry>(geometry, id)
            select (typed, shaped)).OnMainThread;

    // --- [WRITES]

    public IO<Seq<Guid>> Each(RhinoDoc doc, Func<RhinoObject, bool> call)
        => In(doc).Bind(found => IO.lift(() => Calls.Each(
                found.Map(static held => (held.Id, Object: held)).Strict(),
                (target, index) => Fault.Unless(call(target.Object), RhinoReason.Declined, target.Id, index).Map(_ => target.Id))))
            .OnMainThread;

    // --- [HELPERS]

    private static unsafe IO<Seq<RhinoObject>> NativeScan(RhinoDoc doc, ObjectType types, Seq<int> layers)
        => IO.lift(() => {
            rhino_iterator_flags flags = rhino_iterator_flags.normal | rhino_iterator_flags.locked | rhino_iterator_flags.hidden | rhino_iterator_flags.idef
                | rhino_iterator_flags.reference | rhino_iterator_flags.markups
                | (types.HasFlag(ObjectType.Light) ? rhino_iterator_flags.lights : rhino_iterator_flags.none);
            return Grips.Pin<int, Fin<Seq<uint>>>(layers, ptr => Native.Rows<uint, uint>(
                nameof(NativeScan),
                static serial => serial,
                rows => DocumentNative.rhino_object_iterator_read(doc.RuntimeSerialNumber, flags, ptr, (nuint)layers.Count, Guid.Empty, *rows)))
                .Map(serials => serials.Choose(serial => Optional(doc.Objects.Find(serial)))
                    .Filter(found => types is ObjectType.AnyObject || (found.ObjectType & types) is not ObjectType.None)
                    .Strict());
        }).OnMainThread;

    private static IO<Seq<RhinoObject>> ScanLayers(RhinoDoc doc, Seq<int> indices)
        => indices.IsEmpty
            ? IO.pure(Seq<RhinoObject>())
            : Native.Available
                ? NativeScan(doc, ObjectType.AnyObject, indices)
                : IO.lift(() => {
                    FrozenSet<int> allowed = indices.ToFrozenSet();
                    return toSeq(All.Every(ObjectType.AnyObject).Settings
                        .Bind(settings => Conversions.Rows(doc.Objects.GetObjectList(settings)))
                        .Filter(found => allowed.Contains(found.Attributes.LayerIndex))
                        .DistinctBy(static found => found.RuntimeSerialNumber)).Strict();
                });

    private static Fin<Seq<RhinoObject>> Located<TKey>(Seq<TKey> keys, Func<TKey, RhinoObject?> find)
        where TKey : notnull {
        Dictionary<TKey, Option<RhinoObject>> seen = [];
        return Calls.Each(keys, (key, index) => {
            if (!seen.TryGetValue(key, out Option<RhinoObject> cached)) {
                cached = Optional(find(key));
                seen[key] = cached;
            }

            return Conversions.Required(cached, index, key);
        });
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
