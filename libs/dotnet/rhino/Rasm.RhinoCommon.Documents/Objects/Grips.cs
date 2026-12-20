using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public enum GripCommit {
    InPlace = (int)rhino_grip_commit.in_place,
    Copies = (int)rhino_grip_commit.copies,
    GroupedCopies = (int)rhino_grip_commit.grouped_copies,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record GripSet {
    public sealed record Off : GripSet;

    public sealed record ControlPoints : GripSet;

    public sealed record EditPoints : GripSet;

    public sealed record Custom(Guid Kind) : GripSet;

    public static GripSet Of(RhinoObject owner)
        => owner switch {
            { GripsOn: false } => new Off(),
            { EditPointGripsOn: true } => new EditPoints(),
            _ => FromKind(owner.EnabledGripsId),
        };

    internal static GripSet FromKind(Guid kind) => kind == Guid.Empty ? new ControlPoints() : new Custom(kind);
}

public closed record GripReference(Guid OwnerId, GripSet Set) {
    public sealed record Indexed(Guid OwnerId, GripSet Set, int Index) : GripReference(OwnerId, Set) {
        public Indexed(Guid ownerId, Guid kind, int index) : this(ownerId, GripSet.FromKind(kind), index) { }
    }

    public sealed record SubD(Guid OwnerId, GripSet Set, uint ComponentId) : GripReference(OwnerId, Set) {
        public SubD(Guid ownerId, Guid kind, uint componentId) : this(ownerId, GripSet.FromKind(kind), componentId) { }
    }

    public static Option<GripReference> Of(GripObject grip)
        => Optional(grip.Owner).Bind(owner => GripSet.Of(owner) switch {
            GripSet.Off => Option<GripReference>.None,
            var set => Some(Of(owner.Id, set, grip)),
        });

    public IO<GripObject> Find(RhinoDoc doc)
        => IO.lift(() => Conversions.Required(doc.Objects.FindId(OwnerId), subject: this).Bind(owner =>
            Fault.Unless(GripSet.Of(owner) == Set, RhinoReason.Mismatched, this)
                .Bind(_ => Available(owner).Find(row => row.Reference == this).Map(static row => row.Grip).ToFin(Fault.Of(RhinoReason.Missing, this))))).OnMainThread;

    internal static Seq<(GripReference Reference, GripObject Grip)> Available(RhinoObject owner) {
        Guid id = owner.Id;
        GripSet set = GripSet.Of(owner);
        return set is GripSet.Off ? [] : Conversions.Rows(owner.GetGrips()).Map(grip => (Of(id, set, grip), grip));
    }

    internal static Fin<Seq<(GripReference Reference, GripObject Grip)>> Resolve(Seq<GripReference> grips, Seq<RhinoObject> owners) {
        FrozenDictionary<GripReference, GripObject> available = owners.Bind(Available).ToFrozenDictionary(static row => row.Reference, static row => row.Grip);
        return Calls.Each(grips, (key, index) => available.TryGetValue(key, out GripObject? active)
                ? Fin.Succ((Reference: key, Grip: active)) : Fault.Of(RhinoReason.Missing, key, index))
            .Map(static found => toSeq(found.DistinctBy(static row => row.Grip.RuntimeSerialNumber)).Strict());
    }

    private static GripReference Of(Guid owner, GripSet set, GripObject grip)
        => grip.SubDComponentId switch {
            0u => new Indexed(owner, set, grip.Index),
            var component => new SubD(owner, set, component),
        };
}

public readonly union GripMotion(Transform, Vector3d, Point3d, SpaceMorph, Func<Seq<Point3d>, IO<Seq<Point3d>>>);

public sealed record CustomGripsDefinition<T>(
    ObjectGripsType GripsType,
    Func<RhinoObject, Fin<(T State, Seq<Point3d> Locations)>> Build,
    Func<T, Seq<Point3d>, Fin<GeometryBase>> Geometry) where T : notnull {
    public Option<Func<T, Seq<Point3d>, GripsDrawEventArgs, IO<Unit>>> Drawn { get; init; }

    public Option<Func<T, MeshType, IO<Unit>>> UpdatedMesh { get; init; }

    public Option<Func<T, int, (int Dr, int Ds, int Dt), bool, Option<int>>> Neighbor { get; init; }

    public IO<Unit> Register<TGrips>(Func<T, Seq<Point3d>, TGrips> create) where TGrips : DefinedObjectGrips<TGrips, T>, IDefined<CustomGripsDefinition<T>>
        => IO.lift(() => CustomObjectGrips.RegisterGripsEnabler(
            owner => Optional(owner).Iter(live => Build(live).Iter(pair => {
                TGrips grips = create(pair.State, pair.Locations);
                if (!live.EnableCustomGrips(grips)) grips.Dispose();
            })),
            typeof(TGrips))).OnMainThread;
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedObjectGrips<TSelf, T> : CustomObjectGrips
    where TSelf : DefinedObjectGrips<TSelf, T>, IDefined<CustomGripsDefinition<T>> where T : notnull {
    private readonly T _state;

    protected DefinedObjectGrips(T state, Seq<Point3d> locations) : base(TSelf.Definition.GripsType) {
        _state = state;
        foreach (Point3d point in locations) {
            CustomGripObject? grip = new();
            try {
                grip.OriginalLocation = point;
                AddGrip(grip);
                grip = null;
            } finally {
                grip?.Dispose();
            }
        }
    }

    private Seq<Point3d> CurrentLocations()
        => toSeq(Range(0, GripCount)).Map(index => Grip(index).CurrentLocation).Strict();

    protected sealed override GeometryBase? NewGeometry()
        => TSelf.Definition.Geometry(_state, CurrentLocations()).ToOption().ValueUnsafe();

    protected sealed override void OnDraw(GripsDrawEventArgs args) {
        TSelf.Definition.Drawn.Iter(draw => ignore(Session.Run(draw(_state, CurrentLocations(), args))));
        base.OnDraw(args);
    }

    protected sealed override void OnUpdateMesh(MeshType meshType) {
        TSelf.Definition.UpdatedMesh.Iter(update => ignore(Session.Run(update(_state, meshType))));
        base.OnUpdateMesh(meshType);
    }

    protected sealed override GripObject? NeighborGrip(int gripIndex, int dr, int ds, int dt, bool wrap)
        => TSelf.Definition.Neighbor
            .Bind(find => find(_state, gripIndex, (dr, ds, dt), wrap))
            .Filter(index => index >= 0 && index < GripCount)
            .Match(Some: Grip, None: () => base.NeighborGrip(gripIndex, dr, ds, dt, wrap));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Grips {

    public static IO<Seq<GripReference>> Read(RhinoDoc doc, ObjectTarget owners)
        => owners.In(doc).Map(static found => found.Bind(GripReference.Available).Map(static row => row.Reference).Strict()).OnMainThread;

    public static IO<Seq<Guid>> Commit(RhinoDoc doc, ObjectTarget owners, GripCommit commit)
        => (from valid in IO.lift(() => Conversions.Known(commit))
            from found in owners.In(doc)
            let ids = found.Map(static owner => owner.Id).Strict()
            from committed in IO.lift(() => Native.Pinned(
                ids,
                objects => Native.Rows<Guid, Guid>(
                    valid, static id => id, rows => DocumentNative.rhino_grips_commit(doc.RuntimeSerialNumber, objects, (nuint)ids.Count, (rhino_grip_commit)valid, *rows))))
            select committed).OnMainThread;

    public static IO<Seq<Guid>> Show(RhinoDoc doc, ObjectTarget owners, GripSet set)
        => owners.In(doc).Bind(found => IO.lift(() => Calls.Each(found, (owner, index) => {
            GripSet prior = GripSet.Of(owner);
            bool turned = set switch {
                _ when prior == set => true,
                GripSet.Off => TurnedOff(owner),
                GripSet.ControlPoints => owner.EnableGrips(Guid.Empty),
                GripSet.EditPoints => owner.EnableEditPointGrips(),
                GripSet.Custom { Kind: var kind } => kind != Guid.Empty && owner.EnableGrips(kind),
            };
            return Fault.Unless(turned, RhinoReason.Declined, owner.Id, index)
                .Map(_ => Conversions.Present(prior != GripSet.Of(owner), owner.Id));
        }).Map(static changes => changes.Somes().Strict()))).OnMainThread;

    private static bool TurnedOff(RhinoObject owner) {
        owner.GripsOn = false;
        return !owner.GripsOn;
    }

    public static IO<Unit> Drag(RhinoDoc doc, Seq<GripReference> grips, (Vector3d By, Line Pointer, Guid Viewport) motion)
        => PerOwner(doc, grips, (owner, held) => Native.Pinned(held, indices => Native.Value<byte>((owner.id, motion), _ => {
            rhino_grip_drag drag = new() {
                owner = owner,
                grips = indices,
                count = (nuint)held.Count,
                pointer = motion.Pointer,
                delta = motion.By,
                viewport = motion.Viewport,
            };
            return DocumentNative.rhino_grips_drag(&drag);
        })).Map(static _ => unit)).OnMainThread;

    public static IO<Unit> Move(RhinoDoc doc, Seq<GripReference> grips, GripMotion motion)
        => IO.lift(() => Resolved(doc, grips)).Bind(resolved => {
            Seq<Point3d> origins = resolved.Map(static grip => grip.OriginalLocation).Strict();
            Seq<uint> serials = motion is SpaceMorph or Func<Seq<Point3d>, IO<Seq<Point3d>>>
                ? resolved.Map(static grip => grip.RuntimeSerialNumber).Strict() : [];
            IO<Seq<Point3d>> placement = motion switch {
                Transform transform => IO.lift(Fault.Unless(transform.IsValid && transform.IsAffine, RhinoReason.Invalid, transform)
                    .Map(_ => origins.Map(origin => transform * origin))),
                Vector3d delta => IO.lift(Fault.Unless(delta.IsValid, RhinoReason.Invalid, delta).Map(_ => origins.Map(origin => origin + delta))),
                Point3d location => IO.lift(Fault.Unless(location.IsValid, RhinoReason.Invalid, location).Map(_ => origins.Map(_ => location))),
                SpaceMorph morph => IO.lift(() => origins.Map(morph.MorphPoint)),
                Func<Seq<Point3d>, IO<Seq<Point3d>>> map => origins.IsEmpty ? IO.pure(origins) : map(origins),
                null => IO.fail<Seq<Point3d>>(Fault.Of(RhinoReason.Invalid, nameof(motion))),
            };

            Fin<Seq<GripObject>> ResolveCurrent() => serials.IsEmpty ? resolved : Resolved(doc, grips);

            Fin<Unit> Apply(Seq<Point3d> mapped) {
                Seq<Point3d> points = mapped.Strict();
                return from matched in Fault.Unless(points.Count == resolved.Count, RhinoReason.Mismatched, (points.Count, resolved.Count))
                       from valid in Calls.Each(points, static (point, index) => Fault.Unless(point.IsValid, RhinoReason.Invalid, point, index))
                       from current in ResolveCurrent()
                       from active in Fault.Unless(serials.IsEmpty || current.Map(static grip => grip.RuntimeSerialNumber) == serials, RhinoReason.Missing, grips)
                       select motion switch {
                           Transform transform => current.Iter(grip => grip.Move(transform)),
                           Vector3d delta => current.Iter(grip => grip.Move(delta)),
                           Point3d or SpaceMorph or Func<Seq<Point3d>, IO<Seq<Point3d>>> => current.Zip(points).Iter(static target => target.First.Move(target.Second)),
                           null => unit,
                       };
            }

            return placement.Bind(mapped => IO.lift(() => Apply(mapped)).OnMainThread);
        }).OnMainThread;

    public static IO<Unit> UndoMove(RhinoDoc doc, Seq<GripReference> grips)
        => IO.lift(() => Resolved(doc, grips).Map(static found => found.Iter(static grip => grip.UndoMove()))).OnMainThread;

    public static IO<Unit> Delete(RhinoDoc doc, Seq<GripReference> grips)
        => grips.IsEmpty
            ? unitIO.OnMainThread
            : Commits.Commit(doc, nameof(Delete),
                PerOwner(doc, grips, (owner, held) => Native.Available
                    ? Native.Pinned(held, indices => Native.Value<byte>(owner.id, _ => DocumentNative.rhino_grips_delete(owner, indices, (nuint)held.Count)))
                        .Map(static _ => unit)
                    : Conversions.Required(doc.Objects.FindId(owner.id), subject: owner.id)
                        .Bind(found => Fault.Unless(doc.Objects.DeleteGrips(found, held) > 0, RhinoReason.Declined, owner.id))),
                new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> SetWeight(RhinoDoc doc, GripReference grip, double weight)
        => (from valid in IO.lift(() => Fault.Unless(weight is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, weight))
            from found in grip.Find(doc)
            from supported in IO.lift(Fault.Unless(found.Weight != RhinoMath.UnsetValue, RhinoReason.Unsupported, grip))
            from written in IO.lift(() => {
                found.Weight = weight;
                return Fault.Unless(found.Weight == weight, RhinoReason.Declined, grip);
            })
            select written).OnMainThread;

    public static IO<Option<(Vector3d X, Vector3d Y, Vector3d Z)>> Directions(RhinoDoc doc, GripReference grip)
        => grip.Find(doc).Map(static found => Conversions.Present(
            found.GetGripDirections(out Vector3d x, out Vector3d y, out Vector3d z), (X: x, Y: y, Z: z))).OnMainThread;

    public static IO<Option<GripReference>> Neighbors(RhinoDoc doc, GripReference grip, (int Dr, int Ds, int Dt) step, bool wrap = false)
        => grip.Find(doc).Map(found => Optional(found.NeighborGrip(step.Dr, step.Ds, step.Dt, wrap)).Bind(GripReference.Of)).OnMainThread;

    public static IO<Seq<(int I, int J, int K)>> CageCVIndices(RhinoDoc doc, GripReference grip)
        => grip.Find(doc).Bind(found => IO.lift(() => Native.Rows<rhino_cage_cv_index, (int I, int J, int K)>(
            grip,
            static index => (index.i, index.j, index.k),
            rows => DocumentNative.rhino_grip_cage_cv_indices_read(
                new rhino_object { document = doc.RuntimeSerialNumber, id = grip.OwnerId }, found.Index, *rows)))).OnMainThread;

    public static IO<Option<uint>> MeshVertexIndex(RhinoDoc doc, GripReference grip)
        => grip.Find(doc).Bind(found => IO.lift(() => Native.Value<uint>(
            grip,
            vertex => DocumentNative.rhino_grip_mesh_vertex_read(
                new rhino_object { document = doc.RuntimeSerialNumber, id = grip.OwnerId }, found.Index, vertex)).Found)).OnMainThread;

    private static IO<Unit> PerOwner(RhinoDoc doc, Seq<GripReference> grips, Func<rhino_object, Seq<int>, Fin<Unit>> act)
        => IO.lift(() => Resolved(doc, grips)).Bind(resolved => toSeq(resolved.GroupBy(static grip => grip.OwnerId, static grip => grip.Index))
            .IterM(owned => IO.lift(() => act(new rhino_object { document = doc.RuntimeSerialNumber, id = owned.Key }, toSeq(owned)))));

    private static Fin<Seq<GripObject>> Resolved(RhinoDoc doc, Seq<GripReference> grips)
        => from owners in Calls.Each(grips.Map(static grip => grip.OwnerId).Distinct(), (id, index) => Conversions.Required(doc.Objects.FindId(id), index, id))
           from rows in GripReference.Resolve(grips, owners)
           select rows.Map(static row => row.Grip).Strict();

    public static IO<Option<int>> OfCage(RhinoDoc doc, Guid owner, (int I, int J, int K) at)
        => IO.lift(() => Native.Value<int>((owner, at), grip => DocumentNative.rhino_cage_grip_read(
            new rhino_object { document = doc.RuntimeSerialNumber, id = owner }, at.I, at.J, at.K, grip)).Found).OnMainThread;
}
