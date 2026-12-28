using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Blocks;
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
    public sealed record All(params Seq<ObjectEnumeratorSettings> Settings) : ObjectTarget {
        public Option<RhinoViewport> ActiveInViewport { get; init; }

        public Option<Seq<int>> LayerIndices { get; init; }

        public static All Every(ObjectType types, Option<int> layer = default)
            => new(Matching(types, layer), Matching(types, layer, definition: true));

        public static All InViewport(RhinoViewport viewport, ObjectType types = ObjectType.AnyObject)
            => new(Matching(types)) { ActiveInViewport = Some(viewport) };

        public static All InSpace(ActiveSpace space, ObjectType types = ObjectType.AnyObject)
            => new(Matching(types, space: space));

        public static All OfMarkup(Guid markupId) => new(Matching(ObjectType.None, markup: markupId));
    }

    public sealed record Selected(GripTargets Grips = GripTargets.Excluded, bool IncludeSubObjects = false, bool UseFastSelection = false) : ObjectTarget {
        internal ObjectEnumeratorSettings Filter => new() {
            IncludeLights = true,
            IncludeGrips = Grips is not GripTargets.Excluded,
            IncludePhantoms = true,
            SelectedObjectsFilter = true,
            SubObjectSelected = IncludeSubObjects,
            UseFastSelection = UseFastSelection,
        };
    }

    public sealed record Ids(Seq<Guid> Values) : ObjectTarget;

    public sealed record Serials(Seq<uint> Values) : ObjectTarget;

    public sealed record On(Seq<ComponentRef<Layer>> Layers) : ObjectTarget;

    public sealed record Lookup(Func<ObjectTable, IEnumerable<RhinoObject>> Find) : ObjectTarget;

    public sealed record Bounded(ObjectEnumeratorSettings Settings, Func<BoundingBox, bool> Predicate) : ObjectTarget {
        public Option<BoundingBox> CoarseRegion { get; init; }

        public Option<Plane> BoundsPlane { get; init; }

        internal bool Includes(RhinoObject found)
            => CoarseRegion.ForAll(region => found.Geometry?.GetBoundingBox(accurate: false) is not { IsValid: true } coarse
                    || BoundingBox.Intersection(coarse, region).IsValid)
                && BoundsPlane.Match(
                    plane => RhinoObject.GetTightBoundingBox([found], plane, out BoundingBox box) && Predicate(box),
                    () => RhinoObject.GetTightBoundingBox([found], out BoundingBox box) && Predicate(box));
    }

    public sealed record Window(RhinoViewport Viewport, WindowRegion Region, ObjectType Filter) : ObjectTarget {
        public bool Inside { get; init; } = true;

        public bool Crossing { get; init; }
    }

    public sealed record Named(NamedEntry Entry) : ObjectTarget;

    public sealed record Definition(Guid Id) : ObjectTarget;

    public sealed record InstancesOf(Guid Definition) : ObjectTarget;

    public sealed record At(params Seq<Seq<Guid>> Paths) : ObjectTarget;

    public sealed record InGroup(ComponentRef<Group> Address) : ObjectTarget;

    public sealed record LayerTree(ComponentRef<Layer> Root, bool IncludeRoot = true) : ObjectTarget;

    public sealed record Space(ActiveSpace Value, Option<Guid> Viewport = default) : ObjectTarget;

    public sealed record InMarkup(ComponentRef<Markup> Address) : ObjectTarget;

    public sealed record ClippedBy(Guid ClippingPlaneId) : ObjectTarget;

    public sealed record UserString(string Key, Option<string> Value = default, bool CaseSensitive = true, bool SearchGeometry = false, bool SearchAttributes = true) : ObjectTarget {
        public ObjectType Filter { get; init; } = ObjectType.AnyObject;
    }

    public sealed record WithMaterial(int MaterialIndex) : ObjectTarget;

    public sealed record Union(Seq<ObjectTarget> Targets) : ObjectTarget;

    public sealed record Intersect(Seq<ObjectTarget> Targets) : ObjectTarget;

    public sealed record Except(ObjectTarget Included, ObjectTarget Excluded) : ObjectTarget;

    public sealed record Where(ObjectTarget Source, Func<RhinoObject, bool> Predicate) : ObjectTarget;

    // --- [RESOLUTION]

    public IO<Seq<RhinoObject>> In(RhinoDoc doc)
        => (this switch {
            All or Selected or Bounded => Project(doc, Conversions.Rows),
            Ids ids => IO.lift(() => Located(ids.Values, doc.Objects.FindId)),
            Serials serials => IO.lift(() => Located(serials.Values, doc.Objects.Find)),
            On on => on.Layers.MapM(address => Layers.Table.Find(doc, address))
                .Bind(layers => ScanLayers(doc, layers.Map(static layer => layer.Index))),
            Lookup lookup => IO.lift(() => Conversions.Rows(lookup.Find(doc.Objects))),
            Window window => (from viewport in IO.lift(() => InDocument(doc, window.Viewport))
                              from held in Scopes.Acquired(Selection.Read(doc), prior => prior.Select(doc, SelectionChange.Replaced))
                              from found in Selection.Empty.Select(doc, SelectionChange.Replaced)
                                  >> IO.lift(() => window.Region.Find(doc.Objects, viewport, window.Inside, window.Crossing, window.Filter))
                              select found).Bracket(),
            Named named => IO.lift(() => named.Entry.Table.Members.ToFin(Fault.Of(RhinoReason.Unsupported, named.Entry.Table.GetType())))
                .Bind(members => members(doc, named.Entry))
                .Bind(ids => IO.lift(() => Located(ids, doc.Objects.FindId))),
            Definition definition => IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(definition.Id, ignoreDeletedInstanceDefinitions: true), subject: definition.Id)
                .Map(static found => Conversions.Rows(found.GetObjects()))),
            InstancesOf placed => Definitions.Local(doc, placed.Definition).Bind(_ => All.Every(ObjectType.InstanceReference).In(doc))
                .Map(found => found.Filter(item => item is InstanceObject { InstanceDefinition: { } definition } && definition.Id == placed.Definition).Strict()).Bracket(),
            At => Placed(doc).Map(static found => Unique(found.Map(static placed => placed.Object))),
            InGroup group => Groups.Find(doc, group.Address).Map(found => Conversions.Rows(doc.Groups.GroupMembers(found.Index))),
            LayerTree tree => Layers.Table.Find(doc, tree.Root).Bind(root => {
                Seq<int> indices = (tree.IncludeRoot ? Seq(root.Index) : Seq<int>())
                    + Conversions.Rows(root.GetChildren(allChildren: true)).Filter(static child => !child.IsDeleted).Map(static child => child.Index);
                return ScanLayers(doc, indices);
            }),
            Space space => IO.lift(() => space.Viewport.Traverse(id => ViewportIn(doc, id)).As())
                .Bind(view => (All.InSpace(space.Value) with { ActiveInViewport = view }).In(doc)),
            InMarkup markup => Markups.ObjectIds(doc, markup.Address).Bind(ids => IO.lift(() => Located(ids, doc.Objects.FindId))),
            ClippedBy clipped => IO.lift(() =>
                from found in Conversions.Required(doc.Objects.FindId(clipped.ClippingPlaneId), subject: clipped.ClippingPlaneId)
                from plane in Conversions.Cast<ClippingPlaneObject>(found, clipped.ClippingPlaneId)
                select Conversions.Rows(from candidate in doc.Objects.GetObjectList(Matching(ObjectType.None, markups: false)).OfType<RhinoObject>()
                                        let id = candidate.Id
                                        where id != clipped.ClippingPlaneId && plane.ObjectParticipates(id)
                                        select candidate)),
            UserString query => IO.lift(() => Conversions.Rows(doc.Objects.FindByUserString(
                query.Key, query.Value.IfNone("*"), query.CaseSensitive, query.SearchGeometry, query.SearchAttributes, query.Filter))),
            WithMaterial material => IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(Matching(ObjectType.None, markups: false, material: material.MaterialIndex)))),
            Union union => union.Targets.MapM(target => target.In(doc))
                .Map(static sets => Unique(sets.Flatten())),
            Intersect intersect => intersect.Targets.Head.Match(
                Some: first => first.In(doc).Bind(rows => intersect.Targets.Tail.FoldM(
                    toHashSet(rows.Map(static found => found.RuntimeSerialNumber)),
                    (shared, target) => target.In(doc).Map(next => shared.Intersect(next.Map(static found => found.RuntimeSerialNumber))))
                    .Map(shared => rows.Filter(found => shared.Contains(found.RuntimeSerialNumber)).Strict())),
                None: () => IO.pure(Seq<RhinoObject>())),
            Except except =>
                from included in except.Included.In(doc)
                from excluded in except.Excluded.In(doc)
                let denied = excluded.Map(static found => found.RuntimeSerialNumber).ToFrozenSet()
                select included.Filter(found => !denied.Contains(found.RuntimeSerialNumber)).Strict(),
            Where where => where.Source.In(doc).Map(rows => rows.Filter(where.Predicate).Strict()),
        }).OnMainThread;

    public IO<Seq<PlacedObject>> Placed(RhinoDoc doc)
        => (this switch {
            At at => at.Paths.Map(static path => path.Head).Somes().Distinct().MapM(id => Calls.Of(() => doc.Objects.FindId(id)))
                .Bind(owners => {
                    FrozenSet<Seq<Guid>> named = at.Paths.ToFrozenSet();
                    FrozenSet<Seq<Guid>> around = at.Paths.Bind(static path => toSeq(Range(1, path.Count - 1)).Map(count => path.Take(count).Strict())).ToFrozenSet();
                    return Instances.Placed(owners, piece =>
                        (named.Contains(piece.Path) ? BlockEntry.Keep : BlockEntry.Skip) | (around.Contains(piece.Path) ? BlockEntry.Open : BlockEntry.Skip));
                })
                .Bind(found => IO.lift(() => Calls.Each(at.Paths, (path, index) => Conversions.Required(found.Find(piece => piece.Path == path), index, path)))),
            Union union => union.Targets.MapM(target => target.Placed(doc)).Map(static sets => toSeq(sets.Flatten().DistinctBy(static piece => piece.Path)).Strict()),
            Intersect intersect => intersect.Targets.MapM(target => target.Placed(doc)).Map(static sets => sets.Tail.Fold(sets.Head.IfNone([]), static (shared, next) => {
                FrozenSet<Seq<Guid>> paths = next.Map(static piece => piece.Path).ToFrozenSet();
                return shared.Filter(piece => paths.Contains(piece.Path)).Strict();
            })),
            Except except => from included in except.Included.Placed(doc)
                             from excluded in except.Excluded.Placed(doc)
                             let denied = excluded.Map(static piece => piece.Path).ToFrozenSet()
                             select included.Filter(piece => !denied.Contains(piece.Path)).Strict(),
            Where where => where.Source.Placed(doc).Map(found => found.Filter(piece => where.Predicate(piece.Object)).Strict()),
            _ => from found in In(doc)
                 let members = found.Filter(static item => item.IsInstanceDefinitionGeometry).Map(static item => item.Id).ToFrozenSet()
                 from blocks in members.Count is 0 ? IO.pure(Seq<RhinoObject>()) : All.InSpace(ActiveSpace.None, ObjectType.InstanceReference).In(doc)
                 from standing in Instances.Placed(found.Filter(static item => !item.IsInstanceDefinitionGeometry), static _ => BlockEntry.Keep)
                 from inside in Instances.Placed(blocks, piece =>
                     (members.Contains(piece.Object.Id) ? BlockEntry.Keep : BlockEntry.Skip) | (piece.Object is InstanceObject ? BlockEntry.Open : BlockEntry.Skip))
                 select (standing + inside).Strict(),
        }).OnMainThread;

    private static Seq<RhinoObject> Unique(IEnumerable<RhinoObject> rows)
        => toSeq(rows.DistinctBy(static found => found.RuntimeSerialNumber)).Strict();

    private static Fin<RhinoViewport> ViewportIn(RhinoDoc doc, Guid id)
        => Conversions.Required(doc.Views.Find(id)?.MainViewport
            ?? Conversions.Rows(doc.Views.GetPageViews()).SelectMany(static page => Conversions.Rows(page.GetDetailViews()))
                .Select(static detail => detail.Viewport).FirstOrDefault(view => view.Id == id)
            ?? RhinoViewport.FromId(id), subject: id).Bind(view => InDocument(doc, view));

    private static Fin<RhinoViewport> InDocument(RhinoDoc doc, RhinoViewport viewport)
        => viewport.ParentView?.Document is { } owner && owner.RuntimeSerialNumber != doc.RuntimeSerialNumber
            ? Fault.Of(RhinoReason.Mismatched, (doc.RuntimeSerialNumber, viewport.Id))
            : viewport;

    private static Fin<Seq<RhinoObject>> Located<TKey>(Seq<TKey> keys, Func<TKey, RhinoObject?> find) where TKey : notnull {
        Func<TKey, Option<RhinoObject>> located = memoUnsafe((TKey key) => Optional(find(key)));
        return Calls.Each(keys, (key, index) => Conversions.Required(located(key), index, key));
    }

    // --- [ENUMERATION]

    public IO<int> Count(RhinoDoc doc)
        => Project(doc, Enumerable.Count, static (table, settings) => table.ObjectCount(settings)).OnMainThread;

    public IO<bool> Any(RhinoDoc doc)
        => Project(doc, Enumerable.Any).OnMainThread;

    public IO<Option<RhinoObject>> First(RhinoDoc doc)
        => Project(doc, static rows => Optional(rows.FirstOrDefault())).OnMainThread;

    public IO<Seq<Guid>> IdList(RhinoDoc doc)
        => (this is InMarkup markup ? Markups.ObjectIds(doc, markup.Address)
            : Project(doc, static rows => toSeq(rows.Select(static row => row.Id)))
                .Map(ids => (this is All ? ids.Distinct() : ids).Strict())).OnMainThread;

    public static IO<(TObject Object, TGeometry Geometry)> Resolve<TObject, TGeometry>(RhinoDoc doc, Guid id) where TObject : RhinoObject where TGeometry : GeometryBase
        => IO.lift(() =>
            from found in Conversions.Required(doc.Objects.FindId(id), subject: id)
            from typed in Conversions.Cast<TObject>(found, id)
            from geometry in Conversions.Required(typed.Geometry, subject: id)
            from shaped in Conversions.Cast<TGeometry>(geometry, id)
            select (typed, shaped)).OnMainThread;

    public IO<Seq<Guid>> Each(RhinoDoc doc, Func<RhinoObject, bool> call)
        => In(doc).Bind(found => IO.lift(() => Calls.Each(
                found.Map(static held => (held.Id, Object: held)).Strict(),
                (target, index) => Fault.Unless(call(target.Object), RhinoReason.Declined, target.Id, index).Map(_ => target.Id))))
            .OnMainThread;

    // --- [SCANNING]

    private static ObjectEnumeratorSettings Matching(
        ObjectType types, Option<int> layer = default, bool definition = false, ActiveSpace space = ActiveSpace.None,
        bool markups = true, Guid markup = default, int material = RhinoMath.UnsetIntIndex)
        => new() {
            ObjectTypeFilter = types,
            ReferenceObjects = true,
            IncludeLights = types.HasFlag(ObjectType.Light),
            IncludeMarkups = markups && !definition,
            MarkupIdFilter = markup,
            LayerIndexFilter = Conversions.Unset(layer),
            MaterialIndexFilter = material,
            SpaceFilter = space,
            NormalObjects = !definition,
            LockedObjects = !definition,
            HiddenObjects = !definition,
            IdefObjects = definition,
        };

    private static IO<Seq<RhinoObject>> ScanLayers(RhinoDoc doc, Seq<int> indices)
        => indices.Distinct().Strict() switch {
            [] => IO.pure(Seq<RhinoObject>()),
            [int index] => All.Every(ObjectType.AnyObject, Some(index)).In(doc),
            var layers => (All.Every(ObjectType.AnyObject) with { LayerIndices = Some(layers) }).In(doc),
        };

    private IO<T> Project<T>(RhinoDoc doc, Func<IEnumerable<RhinoObject>, T> project, Func<ObjectTable, ObjectEnumeratorSettings, T>? direct = null)
        => this switch {
            All query => IO.lift(() => query.ActiveInViewport.Traverse(view => InDocument(doc, view)).As()
                .Map(active => direct is not null && active.IsNone && query.LayerIndices.IsNone
                    && query.Settings is [{ ClassTypeFilter: null, IncludeGrips: false, IncludePhantoms: false, IdefObjects: false } settings]
                    ? direct(doc.Objects, settings)
                    : project(Candidates(doc, query, active)))),
            Selected query => IO.lift(() => project(Candidates(doc.Objects, query))),
            Bounded query => IO.lift(() => project(Scanned(doc, query.Settings).Where(query.Includes))),
            _ => In(doc).Map(rows => project(rows)),
        };

    private static IEnumerable<RhinoObject> Scanned(RhinoDoc doc, ObjectEnumeratorSettings settings) {
        IEnumerable<RhinoObject> found = doc.Objects.GetObjectList(settings).OfType<RhinoObject>();
        return settings is { IdefObjects: true, DeletedObjects: false }
            ? Held(Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)).Bind(static definition => Conversions.Rows(definition.GetObjectIds())).ToFrozenSet())
            : found;

        IEnumerable<RhinoObject> Held(FrozenSet<Guid> members) => found.Where(row => !row.IsInstanceDefinitionGeometry || members.Contains(row.Id));
    }

    private static IEnumerable<RhinoObject> Candidates(RhinoDoc doc, All query, Option<RhinoViewport> active) {
        IEnumerable<RhinoObject> Matches() => query.Settings switch {
            [ObjectEnumeratorSettings settings] => Scanned(doc, settings),
            var filters => filters.AsEnumerable().SelectMany(settings => Scanned(doc, settings)).DistinctBy(static row => row.RuntimeSerialNumber),
        };
        IEnumerable<RhinoObject> onLayers = query.LayerIndices.Match(
            Some: layers => layers.ToFrozenSet() is { Count: > 0 } allowed ? Matches().Where(row => allowed.Contains(row.Attributes.LayerIndex)) : [],
            None: Matches);
        return active.Match(Some: view => onLayers.Where(row => row.IsActiveInViewport(view)), None: () => onLayers);
    }

    private static IEnumerable<RhinoObject> Candidates(ObjectTable table, Selected query) {
        IEnumerable<RhinoObject> rows = table.GetObjectList(query.Filter).OfType<RhinoObject>();
        return query.Grips is GripTargets.Owners
            ? rows.Select(static row => row is GripObject grip ? grip.Owner : row).OfType<RhinoObject>().DistinctBy(static row => row.RuntimeSerialNumber)
            : rows;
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
            Conversions.Present(reference.SelectionViewDetailSerialNumber())
                .Bind(serial => Optional(reference.Document?.Objects.Find(serial)))
                .Bind(static found => found is DetailViewObject detail ? Conversions.Present(detail.Viewport.Id) : None)
            || Optional(reference.SelectionView()).Map(static view => view.MainViewport.Id)));
}
