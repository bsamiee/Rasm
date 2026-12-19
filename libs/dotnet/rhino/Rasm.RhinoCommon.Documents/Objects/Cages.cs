using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CaptiveChange {
    Capture = (int)rhino_captive_change_kind.capture,
    Release = (int)rhino_captive_change_kind.release,
    ShowGrips = (int)rhino_captive_change_kind.show_grips,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record CagePlace {
    public sealed record Control(Option<ObjectAttributes> Attributes = default, Option<HistoryRecord> History = default, Option<RowOrigin> Origin = default) : CagePlace;

    public sealed record Cage : CagePlace;

    public sealed record Replacing(Guid Id) : CagePlace;
}

public sealed record CaptiveSet(Guid Control, Seq<Guid> Captives);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Cages {

    // --- [PLACEMENT]

    public static IO<Guid> Set(RhinoDoc doc, MorphControl control, CagePlace place)
        => IO.lift(() => place switch {
            CagePlace.Control add => Conversions.Present(doc.Objects.AddMorphControl(
                control,
                add.Attributes.ValueUnsafe(),
                add.History.ValueUnsafe(),
                add.Origin.Exists(static origin => origin == RowOrigin.Reference))).ToFin(Fault.Of(RhinoReason.Declined, place)),
            CagePlace.Cage => Placed(doc, control, place, Guid.Empty),
            CagePlace.Replacing { Id: var id } => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Invalid, place)).Bind(held => Placed(doc, control, place, held)),
        }).OnMainThread;

    private static Fin<Guid> Placed(RhinoDoc doc, MorphControl control, CagePlace place, Guid replaced)
        => Native.Value<Guid>(place, id => DocumentNative.rhino_control_set(
            new rhino_object { document = doc.RuntimeSerialNumber, id = replaced }, (void*)Interop.NativeGeometryConstPointer(control), id), control);

    // --- [CAPTIVES]

    public static IO<Option<CaptiveSet>> Captives(RhinoDoc doc, Guid id)
        => IO.lift(() => Native.Rows<Guid, Guid, Guid>(
                id,
                static captive => captive,
                (control, rows) => DocumentNative.rhino_captives_read(new rhino_object { document = doc.RuntimeSerialNumber, id = id }, control, rows))
            .Map(static read => new CaptiveSet(read.Value, read.Rows))
            .Found).OnMainThread;

    public static IO<Seq<Guid>> Edit(RhinoDoc doc, Guid control, Seq<Guid> objects, CaptiveChange change)
        => IO.lift(() => Conversions.Known(change).Bind(valid => Native.Pinned<Guid, Fin<Seq<Guid>>>(objects, captives => Native.Rows<Guid, Guid>(
            (valid, control, objects), static changed => changed, rows => {
                rhino_captive_change request = new() {
                    control = new rhino_object { document = doc.RuntimeSerialNumber, id = control },
                    captives = captives,
                    count = (nuint)objects.Count,
                    kind = (rhino_captive_change_kind)valid,
                };
                return DocumentNative.rhino_captive_change_apply(&request, *rows);
            })))).OnMainThread;

    public static IO<Seq<Guid>> Capture(RhinoDoc doc, Guid control, Seq<Guid> objects) => Edit(doc, control, objects, CaptiveChange.Capture);

    public static IO<Seq<Guid>> Release(RhinoDoc doc, Guid control, Seq<Guid> objects) => Edit(doc, control, objects, CaptiveChange.Release);

    public static IO<Seq<Guid>> ShowCaptiveGrips(RhinoDoc doc, Guid control, Seq<Guid> objects) => Edit(doc, control, objects, CaptiveChange.ShowGrips);
}
