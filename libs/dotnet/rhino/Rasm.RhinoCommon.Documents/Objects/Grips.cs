using System.Buffers;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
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
        => (owner.GripsOn, owner.EditPointGripsOn, owner.EnabledGripsId) switch {
            (false, _, _) => new Off(),
            (true, true, _) => new EditPoints(),
            (true, false, var kind) when kind != Guid.Empty => new Custom(kind),
            (true, false, _) => new ControlPoints(),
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
        => Optional(grip.Owner).Map(GripSet.Of).Filter(static set => set is not GripSet.Off)
            .Map(set => Of(grip.OwnerId, set, grip));

    public IO<GripObject> Find(RhinoDoc doc)
        => IO.lift(() => Conversions.Required(doc.Objects.FindId(OwnerId), subject: this).Bind(owner =>
            Fault.Unless(GripSet.Of(owner) == Set, RhinoReason.Mismatched, this)
                .Bind(_ => Available(owner).Find(row => row.Reference == this).Map(static row => row.Grip).ToFin(Fault.Of(RhinoReason.Missing, this))))).OnMainThread;

    internal static Seq<(GripReference Reference, GripObject Grip)> Available(RhinoObject owner) {
        Guid id = owner.Id;
        GripSet set = GripSet.Of(owner);
        return set is GripSet.Off ? [] : Conversions.Rows(owner.GetGrips()).Map(grip => (Of(id, set, grip), grip));
    }

    private static GripReference Of(Guid owner, GripSet set, GripObject grip)
        => grip.SubDComponentId switch {
            0u => new Indexed(owner, set, grip.Index),
            var component => new SubD(owner, set, component),
        };
}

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
    internal static T Pin<TItem, T>(Seq<TItem> items, SentEntry<TItem, T> call) where TItem : unmanaged {
        int count = items.Count;
        if (count is 0) return call(value: null);
        TItem[] rented = ArrayPool<TItem>.Shared.Rent(count);
        try {
            int at = 0;
            foreach (TItem item in items) rented[at++] = item;
            fixed (TItem* ptr = rented) return call(ptr);
        } finally {
            ArrayPool<TItem>.Shared.Return(rented);
        }
    }

    public static IO<Seq<GripReference>> Read(RhinoDoc doc, ObjectTarget owners)
        => owners.In(doc).Map(static found => found.Bind(GripReference.Available).Map(static row => row.Reference).Strict()).OnMainThread;

    public static IO<Seq<Guid>> Commit(RhinoDoc doc, ObjectTarget owners, GripCommit commit)
        => (from valid in IO.lift(() => Conversions.Known(commit))
            from found in owners.In(doc)
            let ids = found.Map(static owner => owner.Id).Strict()
            from committed in IO.lift(() => Pin<Guid, Fin<Seq<Guid>>>(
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
                GripSet.Custom { Kind: var kind } => owner.EnableGrips(kind),
            };
            return Fault.Unless(turned, RhinoReason.Declined, owner.Id, index)
                .Map(_ => Conversions.Present(prior != GripSet.Of(owner), owner.Id));
        }).Map(static changes => changes.Somes().Strict()))).OnMainThread;

    private static bool TurnedOff(RhinoObject owner) {
        owner.GripsOn = false;
        return !owner.GripsOn;
    }

    public static IO<Unit> Drag(RhinoDoc doc, Guid owner, Seq<int> grips, (Vector3d By, Line Pointer, Guid Viewport) motion)
        => IO.lift(() => Pin<int, Fin<byte>>(grips, indices => Native.Value<byte>((owner, motion), _ => {
            rhino_grip_drag drag = new() {
                owner = new rhino_object { document = doc.RuntimeSerialNumber, id = owner },
                grips = indices,
                count = (nuint)grips.Count,
                pointer = motion.Pointer,
                delta = motion.By,
                viewport = motion.Viewport,
            };
            return DocumentNative.rhino_grips_drag(&drag);
        }))).OnMainThread.Map(static _ => unit);

    public static IO<Unit> Drag(RhinoDoc doc, Seq<GripReference> grips, (Vector3d By, Line Pointer, Guid Viewport) motion)
        => (from first in IO.lift(Conversions.Required(grips.Head))
            from sameOwner in IO.lift(Fault.Unless(grips.ForAll(grip => grip.OwnerId == first.OwnerId && grip.Set == first.Set), RhinoReason.Mismatched, first))
            from resolved in IO.lift(() => Resolved(doc, grips))
            from moved in Drag(doc, first.OwnerId, resolved.Map(static grip => grip.Index).Strict(), motion)
            select unit).OnMainThread;

    public static IO<Unit> Move(RhinoDoc doc, Seq<GripReference> grips, Transform transform)
        => (from valid in IO.lift(Fault.Unless(transform.IsValid && transform.IsAffine, RhinoReason.Invalid, transform))
            from resolved in IO.lift(() => Resolved(doc, grips))
            from located in IO.lift(Calls.Each(resolved, (grip, index) => Fault.Unless((transform * grip.OriginalLocation).IsValid, RhinoReason.Invalid, grip.OwnerId, index)))
            from moved in IO.lift(() => resolved.Iter(grip => grip.Move(transform)))
            select unit).OnMainThread;

    public static IO<Unit> Move(RhinoDoc doc, Seq<GripReference> grips, Vector3d delta)
        => (from valid in IO.lift(Fault.Unless(delta.IsValid, RhinoReason.Invalid, delta))
            from resolved in IO.lift(() => Resolved(doc, grips))
            from moved in IO.lift(() => resolved.Iter(grip => grip.Move(delta)))
            select unit).OnMainThread;

    public static IO<Unit> Move(RhinoDoc doc, Seq<GripReference> grips, Point3d location)
        => (from valid in IO.lift(Fault.Unless(location.IsValid, RhinoReason.Invalid, location))
            from resolved in IO.lift(() => Resolved(doc, grips))
            from moved in IO.lift(() => resolved.Iter(grip => grip.Move(location)))
            select unit).OnMainThread;

    public static IO<Unit> Morph(RhinoDoc doc, Guid owner, Seq<int> grips, SpaceMorph morph)
        => IO.lift(() => Conversions.Required(doc.Objects.FindId(owner), subject: owner)
            .Bind(found => {
                Seq<GripObject> available = Conversions.Rows(found.GetGrips());
                return Calls.Each(grips, (index, position) =>
                    index >= 0 && index < available.Count
                        ? Fault.Unless(morph.MorphPoint(available[index].OriginalLocation).IsValid, RhinoReason.Invalid, (owner, index), position)
                            .Map(_ => available[index])
                        : Fault.Of(RhinoReason.OutOfRange, (owner, index), position));
            })
            .Bind(targets => Native.Available
                ? MorphNative(doc, owner, grips, morph)
                : targets.Iter(grip => grip.Move(morph.MorphPoint(grip.OriginalLocation))))).OnMainThread;

    public static IO<Unit> Morph(RhinoDoc doc, Seq<GripReference> grips, SpaceMorph morph)
        => grips.IsEmpty
            ? unitIO.OnMainThread
            : (from resolved in IO.lift(() => Resolved(doc, grips))
               from valid in IO.lift(Calls.Each(resolved, (grip, index) =>
                   Fault.Unless(morph.MorphPoint(grip.OriginalLocation).IsValid, RhinoReason.Invalid, (grip.OwnerId, grip.Index), index)))
               select toSeq(resolved.GroupBy(static grip => grip.OwnerId)))
                .Bind(owners => owners.IterM(owned => Native.Available
                    ? IO.lift(() => MorphNative(doc, owned.Key, toSeq(owned).Map(static grip => grip.Index).Strict(), morph))
                    : IO.lift(() => toSeq(owned).Iter(grip => grip.Move(morph.MorphPoint(grip.OriginalLocation)))))).OnMainThread;

    public static IO<Unit> UndoMove(RhinoDoc doc, Seq<GripReference> grips)
        => IO.lift(() => Resolved(doc, grips).Map(static found => found.Iter(static grip => grip.UndoMove()))).OnMainThread;

    public static IO<Unit> Delete(RhinoDoc doc, Guid owner, Seq<int> grips)
        => grips.IsEmpty
            ? unitIO.OnMainThread
            : Commits.Commit(doc, nameof(Delete),
                Native.Available
                    ? IO.lift(() => Pin<int, Fin<byte>>(grips, indices => Native.Value<byte>(owner, _ =>
                        DocumentNative.rhino_grips_delete(new rhino_object { document = doc.RuntimeSerialNumber, id = owner }, indices, (nuint)grips.Count)))).Map(unit)
                    : IO.lift(() => Conversions.Required(doc.Objects.FindId(owner), subject: owner)
                        .Bind(found => Fault.Unless(doc.Objects.DeleteGrips(found, grips) > 0, RhinoReason.Declined, owner))),
                new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> Delete(RhinoDoc doc, Seq<GripReference> grips)
        => grips.IsEmpty
            ? unitIO.OnMainThread
            : Commits.Commit(doc, nameof(Delete),
                IO.lift(() => Resolved(doc, grips))
                    .Bind(resolved => toSeq(resolved.GroupBy(static grip => grip.OwnerId))
                        .MapM(group => Delete(doc, group.Key, toSeq(group).Map(static grip => grip.Index).Strict())).Map(unit)),
                new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> SetWeight(RhinoDoc doc, GripReference grip, double weight)
        => (from valid in IO.lift(() => Fault.Unless(weight is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, weight))
            from found in grip.Find(doc)
            from written in IO.lift(() => { found.Weight = weight; })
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

    private static Fin<Unit> MorphNative(RhinoDoc doc, Guid owner, Seq<int> grips, SpaceMorph morph) {
        GCHandle handle = GCHandle.Alloc(morph);
        try {
            return Pin<int, Fin<byte>>(grips, indices => Native.Value<byte>(owner, _ => {
                rhino_grip_morph nativeMorph = new() {
                    context = (void*)GCHandle.ToIntPtr(handle),
                    morph_point = &MorphCallback,
                    tolerance = morph.Tolerance,
                    preserve_structure = morph.PreserveStructure,
                    quick_preview = morph.QuickPreview,
                };
                return DocumentNative.rhino_grips_morph_callback(
                    new rhino_object { document = doc.RuntimeSerialNumber, id = owner }, indices, (nuint)grips.Count, &nativeMorph);
            })).Map(static _ => unit);
        } finally {
            handle.Free();
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static Point3d MorphCallback(void* context, Point3d point)
        => context is not null && GCHandle.FromIntPtr((nint)context).Target is SpaceMorph morph
            ? Try.lift(() => morph.MorphPoint(point)).Run().IfFail(static error => Session.Failed(error, nameof(MorphCallback)).Return(Point3d.Unset))
            : Point3d.Unset;

    private static Fin<Seq<GripObject>> Resolved(RhinoDoc doc, Seq<GripReference> grips)
        => from owners in Calls.Each(grips.Map(static grip => grip.OwnerId).Distinct(), (id, index) => Conversions.Required(doc.Objects.FindId(id), index: index, subject: id))
           let available = owners.Bind(GripReference.Available).ToFrozenDictionary(static row => row.Reference, static row => row.Grip)
           from found in Calls.Each(grips.Distinct(), (grip, index) => available.TryGetValue(grip, out GripObject? active)
               ? Fin.Succ(active) : Fault.Of(RhinoReason.Missing, grip, index))
           select found;

    public static IO<Option<int>> OfCage(RhinoDoc doc, Guid owner, (int I, int J, int K) at)
        => IO.lift(() => Native.Value<int>((owner, at), grip => DocumentNative.rhino_cage_grip_read(
            new rhino_object { document = doc.RuntimeSerialNumber, id = owner }, at.I, at.J, at.K, grip)).Found).OnMainThread;
}
