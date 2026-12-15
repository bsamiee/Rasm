using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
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
public sealed partial class GripSet {
    public static readonly GripSet Off = new(static found => found.GripsOn = false);
    public static readonly GripSet ControlPoints = new(static found => found.GripsOn = true);
    public static readonly GripSet EditPoints = new(static found => found.EnableEditPointGrips());

    [UseDelegateFromConstructor]
    internal partial bool Turn(RhinoObject found);
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record ControlPlace {
    public sealed record Control : ControlPlace;

    public sealed record Cage : ControlPlace;

    public sealed record Replacing(Guid Id) : ControlPlace;
}

public sealed record CaptiveSet(Guid Control, Seq<Guid> Captives);

public closed record CaptiveEdit {
    public sealed record Capture(Guid Control, Seq<Guid> Objects) : CaptiveEdit;

    public sealed record Release(Guid Control, Seq<Guid> Objects) : CaptiveEdit;

    public sealed record ShowGrips(Guid Control, Seq<Guid> Objects) : CaptiveEdit;
}

public sealed record GripMotion(Vector3d By, Line Pointer, Guid Viewport);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Controls {

    // --- [PLACEMENT]

    public static IO<Guid> Set(RhinoDoc doc, MorphControl control, ControlPlace place)
        => IO.lift(() => place switch {
            ControlPlace.Control => Conversions.Required(Conversions.Present(doc.Objects.AddMorphControl(control)), subject: place),
            ControlPlace.Cage => Placed(doc, control, place, Guid.Empty),
            ControlPlace.Replacing replacing => Placed(doc, control, place, replacing.Id),
        }).OnMainThread;

    private static Fin<Guid> Placed(RhinoDoc doc, MorphControl control, ControlPlace place, Guid replaced)
        => Native.Value<Guid>(place, id => DocumentNative.rasm_rhino_control_set(
            new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = replaced }, (void*)Interop.NativeGeometryConstPointer(control), id), control);

    // --- [CAPTIVES]

    public static IO<Option<CaptiveSet>> Of(RhinoDoc doc, Guid id)
        => IO.lift(() => Captives(doc, id)).OnMainThread;

    private static Fin<Option<CaptiveSet>> Captives(RhinoDoc doc, Guid id) {
        StrongBox<Guid> control = new();
        return Native.Rows<Guid, Guid>(id, static captive => captive, rows => {
            fixed (Guid* found = &control.Value) {
                return DocumentNative.rasm_rhino_captives_read(new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = id }, found, *rows);
            }
        })
            .Map(captives => new CaptiveSet(control.Value, captives))
            .Found;
    }

    public static IO<Seq<Guid>> Edit(RhinoDoc doc, CaptiveEdit edit)
        => IO.lift(() => edit switch {
            CaptiveEdit.Capture capture => Changed(doc, edit, capture.Control, capture.Objects, rasm_rhino_captive_change_kind.capture),
            CaptiveEdit.Release release => Changed(doc, edit, release.Control, release.Objects, rasm_rhino_captive_change_kind.release),
            CaptiveEdit.ShowGrips show => Changed(doc, edit, show.Control, show.Objects, rasm_rhino_captive_change_kind.show_grips),
        }).OnMainThread;

    private static Fin<Seq<Guid>> Changed(RhinoDoc doc, CaptiveEdit edit, Guid control, Seq<Guid> objects, rasm_rhino_captive_change_kind kind)
        => Native.Rows<Guid, Guid>(edit, static changed => changed, rows => {
            fixed (Guid* captives = objects.ToArray()) {
                rasm_rhino_captive_change change = new() {
                    control = new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = control },
                    captives = captives,
                    count = (nuint)objects.Count,
                    kind = kind,
                };
                return DocumentNative.rasm_rhino_captive_change_apply(&change, *rows);
            }
        });
}

public static unsafe class Grips {

    // --- [GRIPS]

    public static IO<Seq<Guid>> Commit(RhinoDoc doc, ObjectTarget owners, GripCommit commit)
        => owners.In(doc).Bind(found => IO.lift(() => Native.Rows<Guid, Guid>(commit, static id => id, rows => {
            fixed (Guid* objects = found.Map(static owner => owner.Id).ToArray()) {
                return DocumentNative.rasm_rhino_grips_commit(doc.RuntimeSerialNumber, objects, (nuint)found.Count, commit.AsCopies, commit.Regroups, *rows);
            }
        }))).OnMainThread;

    public static IO<Seq<Guid>> Show(RhinoDoc doc, ObjectTarget owners, GripSet set)
        => owners.In(doc).Bind(found => IO.lift(() => found
            .Map(owner => (owner.Id, Before: (owner.GripsOn, owner.EnabledGripsId), Turned: set.Turn(owner), After: (owner.GripsOn, owner.EnabledGripsId)))
            .Strict()
            .Filter(static row => row.Before != row.After)
            .Map(static row => row.Id)
            .Strict())).OnMainThread;

    public static IO<Unit> Drag(RhinoDoc doc, Guid owner, Seq<int> grips, GripMotion motion)
        => IO.lift(() => Native.Value<byte>((owner, motion), _ => {
            fixed (int* indices = grips.ToArray()) {
                rasm_rhino_grip_drag drag = new() {
                    owner = new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = owner },
                    grips = indices,
                    count = (nuint)grips.Count,
                    pointer = motion.Pointer,
                    delta = motion.By,
                    viewport = motion.Viewport,
                };
                return DocumentNative.rasm_rhino_grips_drag(&drag);
            }
        })).OnMainThread.Map(static _ => unit);

    public static IO<Option<int>> OfCage(RhinoDoc doc, Guid owner, (int I, int J, int K) at)
        => IO.lift(() => Native.Value<int>((owner, at), grip => DocumentNative.rasm_rhino_cage_grip_read(
            new rasm_rhino_object { document = doc.RuntimeSerialNumber, id = owner }, at.I, at.J, at.K, grip)).Found).OnMainThread;
}
