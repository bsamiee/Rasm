using System.Collections.Generic;
using Rasm.Editing;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Views;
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

        public static All Every(ObjectType types, Option<int> layer = default)
            => new(Matching(types, layer), Matching(types, layer, definition: true));

        public static All InSpace(ActiveSpace space, ObjectType types = ObjectType.AnyObject)
            => new(Matching(types, space: space));

        public static All Shaped
            => new(new ObjectEnumeratorSettings {
                NormalObjects = true,
                LockedObjects = true,
                ReferenceObjects = true,
                ObjectTypeFilter = ObjectType.Brep | ObjectType.Surface | ObjectType.Extrusion | ObjectType.Mesh | ObjectType.SubD | ObjectType.InstanceReference,
            });
    }

    public sealed record Selected(GripTargets Grips = GripTargets.Excluded, bool IncludeSubObjects = false, bool UseFastSelection = false) : ObjectTarget {
        public bool IncludeInactive { get; init; }

        internal ObjectEnumeratorSettings Filter => new() {
            HiddenObjects = IncludeInactive,
            ReferenceObjects = IncludeInactive,
            IncludeMarkups = IncludeInactive,
            IncludeLights = true,
            IncludeGrips = Grips is not GripTargets.Excluded,
            IncludePhantoms = true,
            SelectedObjectsFilter = true,
            SubObjectSelected = IncludeSubObjects,
            UseFastSelection = UseFastSelection,
        };
    }

    public sealed record Ids(Seq<Guid> Values) : ObjectTarget {
        public StateSource<Plane> Placement(RhinoDoc doc, Option<Func<Seq<RhinoObject>, Option<Plane>>> frame = default) {
            FrozenSet<Guid> watched = Values.ToFrozenSet();
            IO<Seq<Plane>> read = IO.lift(Seq<Plane> () => Values.Choose(id => Optional(doc.Objects.FindId(id)).Filter(static found => !found.IsDeleted)).Strict() switch {
                [] => [],
                var found => (frame.Bind(basis => basis(found)) || Standard(found)).ToSeq(),
            }).OnMainThread;
            return StateSource.Of(read,
                (DocumentEvents.ObjectChanges(doc).Choose(change => Touched(change.ObjectId))
                    + DocumentEvents.AttributesChanged.In(doc).Choose(change => Touched(change.RhinoObject.Id))
                    + DocumentEvents.ObjectReplaced.In(doc).Choose(change => Touched(change.Added.Id))).Signal(perTurn: true).Feed,
                commit => from frames in read
                          from held in IO.lift(frames.Head.ToFin(Fault.Of(RhinoReason.Missing, Values)))
                          from next in IO.lift(commit.Change(held))
                          from moved in unless(held == next, Commits.Commit(doc, commit.Name, ObjectEdits.Transform(doc, this, Transform.PlaneToPlane(held, next))).Map(unit)).As()
                          select unit);

            Option<Unit> Touched(Guid id) => Conversions.Present(watched.Contains(id), unit);

            static Option<Plane> Standard(Seq<RhinoObject> found) => found switch {
                [var item] when item.ObjectFrame() is { IsValid: true } held => held,
                _ when RhinoObject.GetTightBoundingBox(found, out BoundingBox box) => Plane.WorldXY with { Origin = box.Center },
                _ => None,
            };
        }
    }

    public sealed record Serials(Seq<uint> Values) : ObjectTarget;

    public sealed record On(Seq<ComponentRef<Layer>> Layers) : ObjectTarget {
        public bool Sublayers { get; init; }
    }

    public sealed record Lookup(Func<ObjectTable, IEnumerable<RhinoObject>> Find) : ObjectTarget;

    public sealed record Window(RhinoViewport Viewport, WindowRegion Region, ObjectType Filter) : ObjectTarget {
        public bool Inside { get; init; } = true;
        public bool Crossing { get; init; }
    }

    public sealed record Named(NamedState State) : ObjectTarget;
    public sealed record Definition(Guid Id) : ObjectTarget;
    public sealed record InstancesOf(Guid Id) : ObjectTarget;
    public sealed record At(params Seq<Seq<Guid>> Paths) : ObjectTarget;
    public sealed record InGroup(ComponentRef<Group> Address) : ObjectTarget;
    public sealed record InMarkup(ComponentRef<Markup> Address) : ObjectTarget;
    public sealed record ClippedBy(Guid ClippingPlaneId) : ObjectTarget;
    public sealed record Union(Seq<ObjectTarget> Targets) : ObjectTarget;
    public sealed record Intersect(Seq<ObjectTarget> Targets) : ObjectTarget;
    public sealed record Except(ObjectTarget Included, ObjectTarget Excluded) : ObjectTarget;
    public sealed record Where(ObjectTarget Source, Func<RhinoObject, bool> Predicate) : ObjectTarget;

    public static Where InRegion(ObjectEnumeratorSettings settings, BoundingBox region, bool accurate = false)
        => new(new All(settings), found => found.Geometry?.GetBoundingBox(accurate).IsDisjoint(region) is false);

    public static Lookup UserString(string key, Option<string> value = default, bool caseSensitive = true, bool searchGeometry = false, bool searchAttributes = true, ObjectType filter = ObjectType.AnyObject)
        => new(objects => objects.FindByUserString(key, value.IfNone("*"), caseSensitive, searchGeometry, searchAttributes, filter));

    // --- [RESOLUTION]

    internal IO<Seq<T>> In<T>(RhinoDoc doc) where T : RhinoObject
        => In(doc).Bind(static found => IO.lift(() => Calls.Each<RhinoObject, T>(found, static (item, index) =>
            item is T typed ? typed : Fault.Of(RhinoReason.Mismatched, (item.Id, item.ObjectType, typeof(T)), index)))).OnMainThread;

    public IO<Seq<RhinoObject>> In(RhinoDoc doc)
        => (this switch {
            All all => IO.lift(() => all.ActiveInViewport.Traverse(view => InDocument(doc, view)).As().Map(view => Conversions.Rows(Candidates(doc, all, view)))),
            Selected selected => IO.lift(() => Conversions.Rows(Candidates(doc.Objects, selected))),
            Ids ids => IO.lift(() => Located(ids.Values, doc.Objects.FindId)),
            Serials serials => IO.lift(() => Located(serials.Values, doc.Objects.Find)),
            On on => on.Layers.MapM(address => Layers.Table.Find(doc, address))
                .Bind(layers => ScanLayers(doc, layers + (on.Sublayers
                    ? layers.Bind(static layer => Conversions.Rows(layer.GetChildren(allChildren: true))).Filter(static child => !child.IsDeleted) : []))),
            Lookup lookup => IO.lift(() => Conversions.Rows(lookup.Find(doc.Objects))),
            Window window => (from viewport in IO.lift(() => InDocument(doc, window.Viewport))
                              from held in Scopes.Acquired(SelectionSet.Read(doc), prior => prior.Select(doc, SelectionChange.Replace))
                              from found in SelectionSet.Empty.Select(doc, SelectionChange.Replace)
                                  >> IO.lift(() => window.Region.Find(doc.Objects, viewport, window.Inside, window.Crossing, window.Filter))
                              select found).Bracket(),
            Named named => named.State.ObjectIds(doc).Bind(ids => IO.lift(() => Located(ids, doc.Objects.FindId))),
            Definition definition => IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(definition.Id, ignoreDeletedInstanceDefinitions: true), subject: definition.Id)
                .Map(static found => Conversions.Rows(found.GetObjects()))),
            InstancesOf placed => Definitions.Local(doc, placed.Id).Bind(_ => All.Every(ObjectType.InstanceReference).In(doc))
                .Map(found => found.Filter(item => item is InstanceObject { InstanceDefinition: { } definition } && definition.Id == placed.Id).Strict()).Bracket(),
            At => Placed(doc).Map(static found => toSeq(found.Map(static placed => placed.Object).DistinctBy(static item => item.RuntimeSerialNumber)).Strict()),
            InGroup group => Groups.Find(doc, group.Address).Map(found => Conversions.Rows(doc.Groups.GroupMembers(found.Index))),
            InMarkup markup => Markups.ObjectIds(doc, markup.Address).Bind(ids => IO.lift(() => Located(ids, doc.Objects.FindId))),
            ClippedBy clipped => IO.lift(() =>
                from found in Conversions.Required(doc.Objects.FindId(clipped.ClippingPlaneId), subject: clipped.ClippingPlaneId)
                from plane in Conversions.Cast<ClippingPlaneObject>(found, clipped.ClippingPlaneId)
                select Conversions.Rows(from candidate in doc.Objects.GetObjectList(Matching(ObjectType.None, markups: false)).OfType<RhinoObject>()
                                        let id = candidate.Id
                                        where id != clipped.ClippingPlaneId && plane.ObjectParticipates(id)
                                        select candidate)),
            Union or Intersect or Except or Where => Combined(target => target.In(doc), static found => found.RuntimeSerialNumber, static found => found),
        }).OnMainThread;

    public IO<Seq<PlacedObject>> Placed(RhinoDoc doc)
        => (this switch {
            At at => at.Paths.Map(static path => path.Head).Somes().Distinct().MapM(id => Calls.Of(() => doc.Objects.FindId(id)))
                .Bind(owners => {
                    FrozenSet<Seq<Guid>> named = at.Paths.ToFrozenSet();
                    FrozenSet<Seq<Guid>> around = at.Paths.Bind(static path => path.Skip(1).Map((_, index) => path.Take(index + 1).Strict())).ToFrozenSet();
                    return Instances.Placed(owners, piece => {
                        Seq<Guid> path = piece.Path;
                        return (named.Contains(path) ? BlockEntry.Keep : BlockEntry.None) | (around.Contains(path) ? BlockEntry.Open : BlockEntry.None);
                    });
                })
                .Bind(found => IO.lift(() => {
                    ILookup<Seq<Guid>, PlacedObject> pieces = found.ToLookup(static piece => piece.Path);
                    return Calls.Each(at.Paths, (path, index) => Conversions.Required(pieces[path].FirstOrDefault(), index, path));
                })),
            Union or Intersect or Except or Where => Combined(target => target.Placed(doc), static piece => piece.Path, static piece => piece.Object),
            All or Selected or Ids or Serials or On or Lookup or Window or Named or Definition or InstancesOf or InGroup or InMarkup or ClippedBy =>
                from found in In(doc)
                let members = found.Filter(static item => item.IsInstanceDefinitionGeometry).Map(static item => item.Id).ToFrozenSet()
                from blocks in members.Count is 0 ? IO.pure(Seq<RhinoObject>()) : All.InSpace(ActiveSpace.None, ObjectType.InstanceReference).In(doc)
                from standing in Instances.Placed(found.Filter(static item => !item.IsInstanceDefinitionGeometry), static _ => BlockEntry.Keep)
                from inside in Instances.Placed(blocks, piece =>
                    (members.Contains(piece.Object.Id) ? BlockEntry.Keep : BlockEntry.None) | (piece.Object is InstanceObject ? BlockEntry.Open : BlockEntry.None))
                select (standing + inside).Strict(),
        }).OnMainThread;

    private IO<Seq<T>> Combined<T, TKey>(Func<ObjectTarget, IO<Seq<T>>> resolve, Func<T, TKey> key, Func<T, RhinoObject> drawn) where TKey : notnull {
        return this switch {
            Union union => union.Targets.MapM(resolve).Map(sets => toSeq(sets.Flatten().DistinctBy(key)).Strict()),
            Intersect intersect => intersect.Targets.MapM(resolve).Map(sets => sets.Tail.Fold(sets.Head.IfNone([]), (held, next) => Kept(held, next, shared: true))),
            Except except => from included in resolve(except.Included)
                             from excluded in resolve(except.Excluded)
                             select Kept(included, excluded, shared: false),
            Where where => resolve(where.Source).Map(rows => rows.Filter(row => where.Predicate(drawn(row))).Strict()),
            _ => resolve(this),
        };

        Seq<T> Kept(Seq<T> rows, Seq<T> others, bool shared) {
            FrozenSet<TKey> keys = others.Map(key).ToFrozenSet();
            return rows.Filter(row => keys.Contains(key(row)) == shared).Strict();
        }
    }

    private static Fin<RhinoViewport> InDocument(RhinoDoc doc, RhinoViewport viewport)
        => viewport.ParentView?.Document is { } owner && owner.RuntimeSerialNumber != doc.RuntimeSerialNumber
            ? Fault.Of(RhinoReason.Mismatched, (doc.RuntimeSerialNumber, viewport.Id))
            : viewport;

    private static Fin<Seq<RhinoObject>> Located<TKey>(Seq<TKey> keys, Func<TKey, RhinoObject?> find) where TKey : notnull {
        Func<TKey, Option<RhinoObject>> located = memoUnsafe((TKey key) => Optional(find(key)));
        return Calls.Each(keys, (key, index) => Conversions.Required(located(key), index, key));
    }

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
        ObjectType types, Option<int> layer = default, bool definition = false, ActiveSpace space = ActiveSpace.None, bool markups = true)
        => new() {
            ObjectTypeFilter = types,
            ReferenceObjects = true,
            IncludeLights = types.HasFlag(ObjectType.Light),
            IncludeMarkups = markups && !definition,
            LayerIndexFilter = Conversions.Unset(layer),
            SpaceFilter = space,
            NormalObjects = !definition,
            LockedObjects = !definition,
            HiddenObjects = !definition,
            IdefObjects = definition,
        };

    private static IO<Seq<RhinoObject>> ScanLayers(RhinoDoc doc, Seq<Layer> rows)
        => rows.Map(static layer => layer.Index).ToFrozenSet() switch {
            { Count: 0 } => IO.pure(Seq<RhinoObject>()),
            { Items: [int index] } => All.Every(ObjectType.AnyObject, Some(index)).In(doc),
            var layers => new Where(All.Every(ObjectType.AnyObject), found => layers.Contains(found.Attributes.LayerIndex)).In(doc),
        };

    private static IEnumerable<RhinoObject> Scanned(RhinoDoc doc, ObjectEnumeratorSettings settings) {
        IEnumerable<RhinoObject> found = doc.Objects.GetObjectList(settings).OfType<RhinoObject>();
        return settings is { IdefObjects: true, DeletedObjects: false }
            ? Held(Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)).Bind(static definition => Conversions.Rows(definition.GetObjectIds())).ToFrozenSet())
            : found;

        IEnumerable<RhinoObject> Held(FrozenSet<Guid> members) => found.Where(row => !row.IsInstanceDefinitionGeometry || members.Contains(row.Id));
    }

    private static IEnumerable<RhinoObject> Candidates(RhinoDoc doc, All query, Option<RhinoViewport> active) {
        IEnumerable<RhinoObject> found = query.Settings switch {
            [ObjectEnumeratorSettings settings] => Scanned(doc, settings),
            var filters => filters.AsEnumerable().SelectMany(settings => Scanned(doc, settings)).DistinctBy(static row => row.RuntimeSerialNumber),
        };
        return active.Match(Some: view => found.Where(row => row.IsActiveInViewport(view)), None: () => found);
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
    public Option<uint> Document { get; init; }
    public Option<int> TrimIndex { get; init; }

    internal static ComponentIndex ComponentOf(Option<ComponentIndex> component, Option<int> trim)
        => trim.Map(static index => new ComponentIndex(ComponentIndexType.BrepTrim, index)).IfNone(() => Conversions.Unset(component));

    public static IO<PickCapture> Of(ObjRef reference) => IO.lift(() => Read(reference)).OnMainThread;

    internal static unsafe PickCapture Read(ObjRef reference) {
        SelectionMethod method = reference.SelectionMethod();
        rhino_pick_location location = RhinoApp.IsOnMainThread && Native.Available
            ? Native.Value<rhino_pick_location>(reference.ObjectId, value => NativeMethods.rhino_pick_location_read((CRhinoObjRef*)reference.ConstPointer(), value), reference).ThrowIfFail()
            : Managed(reference, method);
        RhinoDoc? document = reference.Document;
        return new(reference.ObjectId, Conversions.Present(reference.GeometryComponentIndex), method, Conversions.Present(location.point),
            Conversions.Present(location.curve_parameter), Conversions.Present(location.surface_parameter.IsValid, (location.surface_parameter.X, location.surface_parameter.Y)),
            reference.SelectionViewDetailSerialNumber() switch {
                0 => Optional(reference.SelectionView()).Bind(static view => Conversions.Present(view.MainViewport.Id)),
                var serial when document?.Objects.Find(serial) is DetailViewObject detail => Conversions.Present(Viewports.Id(detail)),
                _ => None,
            }) { Document = Conversions.Serial(document), TrimIndex = Conversions.Present(location.trim_index) };
    }

    private static rhino_pick_location Managed(ObjRef reference, SelectionMethod method) {
        using GeometryBase? surface = Calls.Owner(reference.SurfaceParameter(out double u, out double v));
        BrepTrim? trim = reference.Trim();
        using GeometryBase? trimOwner = Calls.Owner(trim);
        return new() {
            point = reference.SelectionPoint(),
            curve_parameter = method is SelectionMethod.MousePick ? Conversions.Unset(Parameter(reference.CurveParameter(out double t), t)) : RhinoMath.UnsetValue,
            surface_parameter = surface is null ? Point2d.Unset : new Point2d(u, v),
            trim_index = trim?.TrimIndex ?? -1,
        };
    }

    internal static Option<double> Parameter(Curve? curve, double parameter) {
        using GeometryBase? owner = Calls.Owner(curve);
        return owner is null ? None : Conversions.Present(parameter);
    }

    public IO<T> WithReference<T>(RhinoDoc doc, Func<ObjRef, IO<T>> body)
        => (from matched in IO.lift(() => Fault.Unless(Document.ForAll(serial => serial == doc.RuntimeSerialNumber), RhinoReason.Mismatched, (Document, doc.RuntimeSerialNumber, ObjectId)))
            let parameterized = CurveParameter.IsSome || SurfaceParameter.IsSome
            let native = Native.Available && (parameterized || (SelectionPoint.IsSome && (TrimIndex.IsSome || Viewport.IsNone)))
            from reference in use(() => new ObjRef(doc, ObjectId, native ? Conversions.Unset(GeometryComponentIndex) : ComponentOf(GeometryComponentIndex, TrimIndex)))
            from owner in IO.lift(() => Conversions.Required(reference.Object(), subject: ObjectId))
            from marked in native ? IO.lift(() => Located(reference))
                : (from point in SelectionPoint from id in Viewport select (Point: point, Id: id)).Match(
                    Some: pick => Viewports.With(doc, pick.Id, row => Viewports.InViewport(row.View, row.Viewport, row.Pending,
                        Calls.Accepted(() => reference.SetSelectionPoint(pick.Point, row.View)))),
                    None: () => SelectionPoint.IsSome || parameterized ? IO.fail<Unit>(Native.Unavailable) : unitIO)
            from value in body(reference)
            select value).Bracket().OnMainThread;

    private unsafe Fin<Unit> Located(ObjRef reference) {
        rhino_pick_location location = new() {
            point = Conversions.Unset(SelectionPoint),
            curve_parameter = Conversions.Unset(CurveParameter),
            surface_parameter = SurfaceParameter.Map(static uv => new Point2d(uv.U, uv.V)).IfNone(Point2d.Unset),
            trim_index = Conversions.Unset(TrimIndex),
        };
        Fin<Unit> result = NativeMethods.rhino_pick_location_set((CRhinoObjRef*)reference.NonConstPointer(), &location, Conversions.Unset(Viewport)).ToFin(this, unit);
        GC.KeepAlive(reference);
        return result;
    }
}
