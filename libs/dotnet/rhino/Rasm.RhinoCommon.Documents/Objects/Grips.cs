using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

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
}

public closed record GripReference(Guid OwnerId, GripSet Set) {
    public sealed record Indexed(Guid OwnerId, GripSet Set, int Index) : GripReference(OwnerId, Set);

    public sealed record SubD(Guid OwnerId, GripSet Set, uint ComponentId) : GripReference(OwnerId, Set);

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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Grips {
    public static IO<Seq<GripReference>> Read(RhinoDoc doc, ObjectTarget owners)
        => owners.In(doc).Map(static found => found.Bind(GripReference.Available).Map(static row => row.Reference).Strict()).OnMainThread;

    public static IO<Seq<Guid>> Commit(RhinoDoc doc, ObjectTarget owners, GripCommit commit)
        => (from valid in IO.lift(() => Conversions.Known(commit))
            from found in owners.In(doc)
            from committed in IO.lift(() => Native.Pinned<Guid, Fin<Seq<Guid>>>(
                found.Map(static owner => owner.Id).ToArray(),
                objects => Native.Rows<Guid, Guid>(
                    valid, static id => id, rows => DocumentNative.rhino_grips_commit(doc.RuntimeSerialNumber, objects, (nuint)found.Count, (rhino_grip_commit)valid, *rows))))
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
        => IO.lift(() => Native.Pinned<int, Fin<byte>>(grips.ToArray(), indices => Native.Value<byte>((owner, motion), _ => {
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
            from moved in Drag(doc, first.OwnerId, resolved.Map(static grip => grip.Index), motion)
            select unit).OnMainThread;

    public static IO<Unit> Move(RhinoDoc doc, Seq<GripReference> grips, Transform transform)
        => (from valid in IO.lift(Fault.Unless(transform.IsValid && transform.IsAffine, RhinoReason.Invalid, transform))
            from resolved in IO.lift(() => Resolved(doc, grips))
            from located in IO.lift(Calls.Each(resolved, (grip, index) => Fault.Unless((transform * grip.OriginalLocation).IsValid, RhinoReason.Invalid, grip.OwnerId, index)))
            from moved in IO.lift(() => resolved.Iter(grip => grip.Move(transform)))
            select unit).OnMainThread;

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
