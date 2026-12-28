using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.UI;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ObjectPlacement {
    public static StateSource<Plane> Of(RhinoDoc doc, params Seq<Guid> objects) {
        IO<Seq<Plane>> read = IO.lift(() => Framed(doc, objects).ToSeq()).OnMainThread;
        return StateSource.Of(read, Touched(doc, objects).PerTurn().Signal().Feed, commit =>
            from frames in read
            from held in IO.lift(frames.Head.ToFin(Fault.Of(RhinoReason.Missing, objects)))
            from next in IO.lift(commit.Change(held))
            from moved in unless(held == next, Commits.Commit(doc, LocalText.Of("Move").Local,
                ObjectEdits.Transform(doc, new ObjectTarget.Ids(objects), Transform.PlaneToPlane(held, next))).Map(unit)).As()
            select unit);
    }

    private static HostEvent<Unit> Touched(RhinoDoc doc, Seq<Guid> objects)
        => (DocumentEvents.ObjectAdded.In(doc) + DocumentEvents.ObjectDeleted.In(doc) + DocumentEvents.ObjectUndeleted.In(doc))
                .Choose(change => Conversions.Present(objects.Exists(id => id == change.ObjectId), unit))
            + DocumentEvents.ObjectReplaced.In(doc).Choose(change => Conversions.Present(objects.Exists(id => id == change.Added.Id), unit));

    private static Option<Plane> Framed(RhinoDoc doc, Seq<Guid> objects)
        => objects.Choose(id => Optional(doc.Objects.FindId(id)).Filter(static found => !found.IsDeleted)).Strict() switch {
            { IsEmpty: false } found when RhinoObject.GetTightBoundingBox(found, out BoundingBox box) => Some(Plane.WorldXY with { Origin = box.Center }),
            _ => None,
        };
}
