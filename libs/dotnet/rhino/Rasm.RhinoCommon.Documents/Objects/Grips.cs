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
}

public closed record GripReference(Guid OwnerId, Guid Kind) {
    public sealed record Indexed(Guid OwnerId, Guid Kind, int Index) : GripReference(OwnerId, Kind);

    public sealed record SubD(Guid OwnerId, Guid Kind, uint ComponentId) : GripReference(OwnerId, Kind);

    public static Option<GripReference> Of(GripObject grip)
        => Optional(grip.Owner).Map(owner => Of(owner.Id, owner.EnabledGripsId, grip));

    public IO<GripObject> Find(RhinoDoc doc)
        => IO.lift(() => Conversions.Required(doc.Objects.FindId(OwnerId), subject: this)
            .Bind(owner => Available(owner).Find(row => row.Reference == this).Map(static row => row.Grip).ToFin(Fault.Of(RhinoReason.Missing, this))))
            .OnMainThread;

    internal static Seq<(GripReference Reference, GripObject Grip)> Available(RhinoObject owner) {
        Guid id = owner.Id;
        Guid kind = owner.EnabledGripsId;
        return Conversions.Rows(owner.GetGrips()).Map(grip => (Of(id, kind, grip), grip));
    }

    private static GripReference Of(Guid owner, Guid kind, GripObject grip)
        => grip.SubDComponentId switch {
            0u => new Indexed(owner, kind, grip.Index),
            var component => new SubD(owner, kind, component),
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
            (bool Enabled, Guid Kind) prior = (owner.GripsOn, owner.EnabledGripsId);
            bool turned = set switch {
                GripSet.Off => TurnedOff(owner),
                GripSet.ControlPoints => owner.EnableGrips(Guid.Empty),
                GripSet.EditPoints => owner.EnableEditPointGrips(),
                GripSet.Custom { Kind: var kind } => owner.EnableGrips(kind),
            };
            return Fault.Unless(turned, RhinoReason.Declined, owner.Id, index)
                .Map(_ => Conversions.Present(prior != (owner.GripsOn, owner.EnabledGripsId), owner.Id));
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

    public static IO<Option<int>> OfCage(RhinoDoc doc, Guid owner, (int I, int J, int K) at)
        => IO.lift(() => Native.Value<int>((owner, at), grip => DocumentNative.rhino_cage_grip_read(
            new rhino_object { document = doc.RuntimeSerialNumber, id = owner }, at.I, at.J, at.K, grip)).Found).OnMainThread;
}
