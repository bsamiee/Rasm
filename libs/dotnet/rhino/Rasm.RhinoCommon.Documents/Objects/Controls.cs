using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class GripCommit {
    public static readonly GripCommit InPlace = new(asCopies: false, regroups: false);
    public static readonly GripCommit Copies = new(asCopies: true, regroups: false);
    public static readonly GripCommit GroupedCopies = new(asCopies: true, regroups: true);

    internal bool AsCopies { get; }

    internal bool Regroups { get; }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class CaptiveChange {
    public static readonly CaptiveChange Capture = new(rhino_captive_change_kind.capture);
    public static readonly CaptiveChange Release = new(rhino_captive_change_kind.release);
    public static readonly CaptiveChange ShowGrips = new(rhino_captive_change_kind.show_grips);

    internal rhino_captive_change_kind Kind { get; }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class GripSet {
    public static readonly GripSet Off = new(static found => {
        found.GripsOn = false;
        return !found.GripsOn;
    });
    public static readonly GripSet ControlPoints = new(static found => found.EnableGrips(Guid.Empty));
    public static readonly GripSet EditPoints = new(static found => found.EnableEditPointGrips());

    [UseDelegateFromConstructor]
    internal partial bool Turn(RhinoObject found);
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record ControlPlace {
    public sealed record Control(Option<ObjectAttributes> Attributes = default, Option<HistoryRecord> History = default, Option<RowOrigin> Origin = default) : ControlPlace;

    public sealed record Cage : ControlPlace;

    public sealed record Replacing(Guid Id) : ControlPlace;
}

public sealed record CaptiveSet(Guid Control, Seq<Guid> Captives);

public sealed record CaptiveEdit(CaptiveChange Change, Guid Control, Seq<Guid> Objects);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Controls {

    // --- [PLACEMENT]

    public static IO<Guid> Set(RhinoDoc doc, MorphControl control, ControlPlace place)
        => IO.lift(() => place switch {
            ControlPlace.Control add => Conversions.Present(doc.Objects.AddMorphControl(control, add.Attributes.ValueUnsafe(), add.History.ValueUnsafe(),
                add.Origin.Exists(static origin => origin == RowOrigin.Reference))).ToFin(Fault.Of(RhinoReason.Declined, place)),
            ControlPlace.Cage => Placed(doc, control, place, Guid.Empty),
            ControlPlace.Replacing { Id: var id } => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Invalid, place)).Bind(held => Placed(doc, control, place, held)),
        }).OnMainThread;

    private static Fin<Guid> Placed(RhinoDoc doc, MorphControl control, ControlPlace place, Guid replaced)
        => Native.Value<Guid>(place, id => DocumentNative.rhino_control_set(
            new rhino_object { document = doc.RuntimeSerialNumber, id = replaced }, (void*)Interop.NativeGeometryConstPointer(control), id), control);

    // --- [CAPTIVES]

    public static IO<Option<CaptiveSet>> Of(RhinoDoc doc, Guid id) => IO.lift(() => Native.Rows<Guid, Guid, Guid>(
                id, static captive => captive, (control, rows) => DocumentNative.rhino_captives_read(new rhino_object { document = doc.RuntimeSerialNumber, id = id }, control, rows))
            .Map(static read => new CaptiveSet(read.Value, read.Rows))
            .Found).OnMainThread;

    public static IO<Seq<Guid>> Edit(RhinoDoc doc, CaptiveEdit edit)
        => IO.lift(() => Native.Pinned<Guid, Fin<Seq<Guid>>>(edit.Objects.ToArray(), captives => Native.Rows<Guid, Guid>(edit, static changed => changed, rows => {
            rhino_captive_change change = new() {
                control = new rhino_object { document = doc.RuntimeSerialNumber, id = edit.Control },
                captives = captives,
                count = (nuint)edit.Objects.Count,
                kind = edit.Change.Kind,
            };
            return DocumentNative.rhino_captive_change_apply(&change, *rows);
        }))).OnMainThread;
}

public static unsafe class Grips {

    // --- [GRIPS]

    public static IO<Seq<Guid>> Commit(RhinoDoc doc, ObjectTarget owners, GripCommit commit)
        => owners.In(doc).Bind(found => IO.lift(() => Native.Pinned<Guid, Fin<Seq<Guid>>>(found.Map(static owner => owner.Id).ToArray(), objects => Native.Rows<Guid, Guid>(
                commit, static id => id, rows => DocumentNative.rhino_grips_commit(doc.RuntimeSerialNumber, objects, (nuint)found.Count, commit.AsCopies, commit.Regroups, *rows)))))
            .OnMainThread;

    public static IO<Seq<Guid>> Show(RhinoDoc doc, ObjectTarget owners, GripSet set)
        => Show(doc, owners, set.Turn);

    public static IO<Seq<Guid>> Show(RhinoDoc doc, ObjectTarget owners, Guid kind)
        => Show(doc, owners, owner => owner.EnableGrips(kind));

    private static IO<Seq<Guid>> Show(RhinoDoc doc, ObjectTarget owners, Func<RhinoObject, bool> turn)
        => owners.In(doc).Bind(found => IO.lift(() => Products.Each(found, (owner, index) => {
            (bool Enabled, Guid Kind) prior = (owner.GripsOn, owner.EnabledGripsId);
            return Fault.Unless(turn(owner), RhinoReason.Declined, owner.Id, index)
                .Map(_ => Conversions.Present(prior != (owner.GripsOn, owner.EnabledGripsId), owner.Id));
        }).Map(static changes => changes.Somes().Strict()))).OnMainThread;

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
