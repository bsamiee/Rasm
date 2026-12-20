using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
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
            Address(doc, replaced), (void*)Interop.NativeGeometryConstPointer(control), id), control);

    public static IO<Guid> SetLattice(RhinoDoc doc, Func<Func<nint, Fin<Guid>>, IO<Guid>> source, Option<Guid> replace = default, Option<ObjectAttributes> attributes = default)
        => IO.lift(() => Fault.Unless(replace.IsNone || attributes.IsNone, RhinoReason.Invalid, replace)
                .Bind(_ => replace.Traverse(id => Revision(doc, id)).As()))
            .Bind(target => source(lattice => target.Match(
                Some: revision => Current(doc, revision).Bind(id => Native.Value<Guid>(revision, result =>
                    DocumentNative.rhino_control_set(Address(doc, id), (void*)lattice, result))),
                None: () => Native.Value<Guid>(replace, id => DocumentNative.rhino_cage_add(doc.RuntimeSerialNumber, (void*)lattice,
                    (void*)attributes.Map(Native.ConstPointer).IfNone(nint.Zero), id), attributes.ValueUnsafe())))).OnMainThread;

    // --- [CAPTIVES]

    public static IO<Option<CaptiveSet>> Captives(RhinoDoc doc, Guid id)
        => Relationships(doc, id).Map(static found => found.Map(static read =>
            new CaptiveSet(read.Control, read.Captives.Filter(static captive => captive.Live).Map(static captive => captive.Id).Strict())));

    public static IO<Option<(Guid Control, Seq<(Guid Id, bool Live)> Captives)>> Relationships(RhinoDoc doc, Guid id)
        => IO.lift(() => Native.Rows<Guid, rhino_captive_link, (Guid Id, bool Live)>(id, static link => (link.id, link.live),
                (control, rows) => DocumentNative.rhino_captive_links_read(Address(doc, id), control, rows))
            .Map(static read => (Control: read.Value, Captives: read.Rows)).Found).OnMainThread;

    public static IO<Seq<Guid>> Edit(RhinoDoc doc, Guid control, Seq<Guid> objects, CaptiveChange change)
        => (from valid in IO.lift(() => Conversions.Known(change))
            from owner in IO.lift(() => Revision(doc, control))
            let captives = objects.Strict()
            let edit = IO.lift(() => Current(doc, owner).Bind(id => Apply(doc, id, captives, valid))).OnMainThread
            from edited in valid is CaptiveChange.Capture
                ? Commits.Commit(doc, nameof(Capture), edit, new Redraw.Silent()).Map(static committed => committed.Value)
                : edit
            select edited).OnMainThread;

    private static Fin<Seq<Guid>> Apply(RhinoDoc doc, Guid control, Seq<Guid> objects, CaptiveChange change)
        => Native.Pinned(objects, captives => Native.Rows<Guid, Guid>((change, control, objects), static changed => changed, rows => {
            rhino_captive_change request = new() {
                control = Address(doc, control),
                captives = captives,
                count = (nuint)objects.Count,
                kind = (rhino_captive_change_kind)change,
            };
            return DocumentNative.rhino_captive_change_apply(&request, *rows);
        }));

    public static IO<Seq<Guid>> Capture(RhinoDoc doc, Guid control, Seq<Guid> objects) => Edit(doc, control, objects, CaptiveChange.Capture);

    public static IO<Seq<Guid>> Release(RhinoDoc doc, Guid control, Seq<Guid> objects) => Edit(doc, control, objects, CaptiveChange.Release);

    public static IO<Seq<Guid>> ShowCaptiveGrips(RhinoDoc doc, Guid control, Seq<Guid> objects) => Edit(doc, control, objects, CaptiveChange.ShowGrips);

    private static Fin<ObjectRevision> Revision(RhinoDoc doc, Guid id)
        => from named in Fault.Unless(id != Guid.Empty, RhinoReason.Invalid, id)
           from owner in Conversions.Required(doc.Objects.FindId(id), subject: id)
           select ObjectRevision.Of(owner);

    private static Fin<Guid> Current(RhinoDoc doc, ObjectRevision revision)
        => Fault.Unless(doc.Objects.FindId(revision.Id)?.RuntimeSerialNumber == revision.RuntimeSerialNumber, RhinoReason.Mismatched, revision)
            .Map(_ => revision.Id);

    private static rhino_object Address(RhinoDoc doc, Guid id) => new() { document = doc.RuntimeSerialNumber, id = id };
}
