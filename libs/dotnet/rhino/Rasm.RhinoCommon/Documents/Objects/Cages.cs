using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CaptiveChange {
    Capture = (int)rhino_captive_change.capture,
    Release = (int)rhino_captive_change.release,
    ShowGrips = (int)rhino_captive_change.show_grips,
}

public closed record CagePlace {
    public sealed record Control(Option<ObjectAttributes> Attributes = default, Option<HistoryRecord> History = default, bool Reference = false) : CagePlace;
    public sealed record Cage(Option<ObjectAttributes> Attributes = default) : CagePlace;
    public sealed record Replacing(Guid Id, bool PreserveGrips = true) : CagePlace;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Cages {
    public static IO<Guid> Set(RhinoDoc doc, MorphControl control, CagePlace place)
        => IO.lift(() => place switch {
            CagePlace.Control add => Conversions.Present(doc.Objects.AddMorphControl(
                control,
                add.Attributes.ValueUnsafe(),
                add.History.ValueUnsafe(),
                add.Reference)).ToFin(Fault.Of(RhinoReason.Declined, place)),
            CagePlace.Cage { Attributes: var attributes } => ObjectEdits.SetGeometry(doc, place, Guid.Empty, control, attributes),
            CagePlace.Replacing replacement => Conversions.Present(replacement.Id).ToFin(Fault.Of(RhinoReason.Invalid, place))
                .Bind(id => ObjectEdits.SetGeometry(doc, place, id, control, preserveGrips: replacement.PreserveGrips)),
        }).OnMainThread;

    public static IO<Option<(Guid Control, Seq<(Guid Id, bool Live)> Captives)>> Captives(RhinoDoc doc, Guid id)
        => IO.lift(() => Native.Rows<Guid, rhino_captive, (Guid Id, bool Live)>(id, static link => (link.id, link.live),
                (control, rows) => NativeMethods.rhino_captives_read(Native.Address(doc, id), control, rows))
            .Map(static read => (Control: read.Value, Captives: read.Rows)).Found).OnMainThread;

    public static IO<Seq<Guid>> Edit(RhinoDoc doc, Guid control, Seq<Guid> objects, CaptiveChange change) {
        IO<Seq<Guid>> edited = IO.lift(() => Conversions.Known(change).Bind(valid => Native.Refusing(refused => Native.Pinned(objects.Strict(), captives =>
            Native.Rows<Guid, Guid>((change, control, objects), static changed => changed, rows => NativeMethods.rhino_captives_change(
                Native.Address(doc, control), (rhino_captive_change)valid, captives, (nuint)objects.Count, *rows, refused))))));
        return change is CaptiveChange.Capture ? Commits.Write(doc, edited) : edited.OnMainThread;
    }
}
