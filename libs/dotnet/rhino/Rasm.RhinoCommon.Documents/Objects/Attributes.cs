using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class MeshModifier {

    // --- [KINDS]

    public static readonly MeshModifier Displacement = new(static modifiers => modifiers.Displacement is not null);
    public static readonly MeshModifier EdgeSoftening = new(static modifiers => modifiers.EdgeSoftening is not null);
    public static readonly MeshModifier Thickening = new(static modifiers => modifiers.Thickening is not null);
    public static readonly MeshModifier CurvePiping = new(static modifiers => modifiers.CurvePiping is not null);
    public static readonly MeshModifier ShutLining = new(static modifiers => modifiers.ShutLining is not null);

    // --- [PRESENCE]

    [UseDelegateFromConstructor]
    public partial bool IsAttached(File3dmMeshModifiers modifiers);
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record DecalEdit {
    public sealed record Add(DecalCreateParams Value) : DecalEdit;

    public sealed record Update(uint Crc, Decal Value) : DecalEdit;

    public sealed record Move(uint Crc, Transform By) : DecalEdit;

    public sealed record Show(uint Crc, bool Visible) : DecalEdit;

    public sealed record Order(uint Crc, int Position) : DecalEdit;

    public sealed record Remove(uint Crc) : DecalEdit;

    public sealed record Cull : DecalEdit;

    public sealed record Clear : DecalEdit;
}

public sealed record DecalState(uint Crc, Guid Texture, bool Visible, Interval Horizontal, Interval Vertical, (Interval U, Interval V) Bounds) {
    public static IO<Seq<DecalState>> Read(ObjectAttributes attributes)
        => Scopes.Acquired(IO.lift(() => toSeq(attributes.Decals).Strict())).Map(static decals => decals.Map(Of).Strict()).Bracket();

    private static DecalState Of(Decal decal) {
        decal.HorzSweep(out double horizontalStart, out double horizontalEnd);
        decal.VertSweep(out double verticalStart, out double verticalEnd);
        decal.GetUVBounds(out double minU, out double minV, out double maxU, out double maxV);
        return new(unchecked((uint)decal.CRC), decal.TextureInstanceId, decal.IsVisible, new(horizontalStart, horizontalEnd), new(verticalStart, verticalEnd), (new(minU, maxU), new(minV, maxV)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AttributeSteps {

    // --- [STEPS]

    public static Step<ObjectAttributes> DisplayMode(Option<Guid> mode, Option<Guid> viewport = default) {
        Guid id = Conversions.Unset(viewport);
        bool Matches(ObjectAttributes staged) {
            Guid wanted = Conversions.Unset(mode);
            Guid fallback = staged.GetDisplayModeOverride(Guid.Empty);
            Guid found = staged.GetDisplayModeOverride(id);
            if (id == Guid.Empty || found != fallback || fallback == Guid.Empty)
                return found == wanted && mode.ForAll(static value => value != Guid.Empty);
            using ObjectAttributes? copy = staged.Duplicate();
            if (copy is null)
                return false;
            copy.RemoveDisplayModeOverride(id);
            bool inherited = EditStage.Archived<ObjectAttributes>(static held => held.Duplicate())(staged, copy);
            return inherited ? mode.IsNone : mode == Some(found);
        }

        return Step.Then<ObjectAttributes>(staged => mode.Match(
            Some: wanted => IO.lift(() => Conversions.Required(DisplayModeDescription.GetDisplayMode(wanted), subject: wanted))
                .Bind(description => IO.lift(() => {
                    _ = staged.SetDisplayModeOverride(description, id);
                    return Fault.Unless(Matches(staged), RhinoReason.Declined, (wanted, id)).Map(_ => staged);
                })),
            None: () => id == Guid.Empty
                ? IO.lift(() => Restaged(staged, nameof(DisplayMode), DocumentNative.rhino_default_override_remove)).OnMainThread
                : IO.lift(() => staged.RemoveDisplayModeOverride(id)).Map(_ => staged))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(Matches),
        };
    }

    public static Step<ObjectAttributes> HiddenInDetails(Seq<Guid> details) {
        HashSet<Guid> wanted = toHashSet(details);
        bool Matches(ObjectAttributes staged) => toHashSet(staged.GetHideInDetailOverrides()) == wanted;

        return Step.Then<ObjectAttributes>(staged => IO.lift(() => {
            HashSet<Guid> held = toHashSet(staged.GetHideInDetailOverrides());
            _ = (held - wanted).Iter(id => staged.RemoveHideInDetailOverride(id));
            _ = (wanted - held).Iter(id => staged.AddHideInDetailOverride(id));
            return Fault.Unless(Matches(staged), RhinoReason.Declined, details).Map(_ => staged);
        })) with { Holds = Some<Func<ObjectAttributes, bool>>(Matches) };
    }

    public static Step<ObjectAttributes> ActiveIn(Seq<Guid> viewports, bool active)
        => Step.Of<ObjectAttributes>(staged => staged.SetActiveInViewportOverrides([.. viewports.Distinct()], active));

    public static Step<ObjectAttributes> Text(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => UserText.Staged<ObjectAttributes>(edits, static attributes => attributes);

    public static Step<ObjectAttributes> Material(MaterialRefCreateParams material)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => Fault.Unless(material.PlugInId != Guid.Empty, RhinoReason.Invalid, material.PlugInId))
            >> use(Calls.Of(() => staged.MaterialRefs.Create(material)))
            .Bind(created => IO.lift(() => staged.MaterialRefs.Add(material.PlugInId, created)))
            .Bracket());

    public static Step<ObjectAttributes> RemoveMaterial(Guid plugIn)
        => Step.Of<ObjectAttributes>(staged => staged.MaterialRefs.Remove(plugIn)) with {
            Holds = Some<Func<ObjectAttributes, bool>>(staged => !staged.MaterialRefs.ContainsKey(plugIn)),
        };

    public static unsafe Step<ObjectAttributes> Decals(DecalEdit edit)
        => Step.Then<ObjectAttributes>(staged => edit switch {
            DecalEdit.Add add => use(Calls.Of(() => Decal.Create(add.Value)))
                .Bind(created => IO.lift(() => Fault.Unless(staged.Decals.Add(created) is not 0u, RhinoReason.Declined, add)))
                .Bracket()
                .Map(_ => staged),
            DecalEdit.Clear => IO.lift(staged.Decals.RemoveAllDecals).Map(_ => staged),
            DecalEdit.Remove remove => Scopes.Acquired(IO.lift(() => toSeq(staged.Decals).Strict()))
                .Bind(decals => IO.lift(() => decals.Find(decal => unchecked((uint)decal.CRC) == remove.Crc).ToFin(Fault.Of(RhinoReason.Missing, remove.Crc))
                    .Bind(decal => Fault.Unless(staged.Decals.Remove(decal), RhinoReason.Declined, remove.Crc))))
                .Bracket()
                .Map(_ => staged),
            DecalEdit.Update update => Edited(staged, edit, new() {
                kind = rhino_decal_edit_kind.update, crc = update.Crc, data = new() { decal = (void*)update.Value.ConstPointer() },
            }),
            DecalEdit.Move move => Edited(staged, edit, new() { kind = rhino_decal_edit_kind.transform, crc = move.Crc, data = new() { transform = move.By } }),
            DecalEdit.Show show => Edited(staged, edit, new() { kind = rhino_decal_edit_kind.show, crc = show.Crc, data = new() { visible = show.Visible } }),
            DecalEdit.Order order => Edited(staged, edit, new() { kind = rhino_decal_edit_kind.order, crc = order.Crc, data = new() { position = order.Position } }),
            DecalEdit.Cull => Edited(staged, edit, new() { kind = rhino_decal_edit_kind.cull }),
        });

    // --- [NATIVE]

    private static unsafe IO<ObjectAttributes> Edited(ObjectAttributes staged, DecalEdit edit, rhino_decal_edit description)
        => IO.lift(() => Restaged(staged, edit, (archive, rows) => {
            rhino_decal_edit lowered = description;
            uint crc = 0u;
            return DocumentNative.rhino_decal_edit_apply(archive, &lowered, &crc, rows);
        })).OnMainThread;

    private static Fin<ObjectAttributes> Restaged(ObjectAttributes staged, object subject, Func<rhino_archive, rhino_rows, rhino_status> edit)
        => Native.Archived(Some(staged), archive => Native.Read<byte, rhino_archive, Fin<ObjectAttributes>>(
                subject, rows => rows switch {
                    [var row] => Native.Unarchived<ObjectAttributes>(row),
                    [] => Fault.Of(RhinoReason.Missing, subject),
                    _ => Fault.Of(RhinoReason.Mismatched, (subject, rows.Length)),
                }, (_, rows) => edit(archive, rows), staged, subject))
            .Bind(static result => result)
            .Bind(static result => result.Rows);

    // --- [FACTS]

    extension(ObjectAttributes attributes) {
        public bool HasCustomLinetype => Held(attributes.GetCustomLinetype());

        public bool HasCustomSectionStyle => Held(attributes.GetCustomSectionStyle());

        public bool HasCustomMeshing => Held(attributes.CustomMeshingParameters);

        public Seq<MeshModifier> MeshModifiers
            => Optional(attributes.File3dmMeshModifiers).Map(static held => toSeq(MeshModifier.Items).Filter(modifier => modifier.IsAttached(held)).Strict()).IfNone([]);

        public Option<(Seq<Guid> Viewports, bool Active)> ActiveInViewports
            => attributes.GetActiveInViewportOverrides(out Guid[] ids, out bool active) ? Some((Viewports: Conversions.Rows(ids), Active: active)) : None;

        public Option<bool> ActiveInViewport(Guid viewport) => Conversions.Present(attributes.HasActiveInViewportOverride(viewport, out bool active), active);
    }

    private static bool Held(IDisposable? owned) {
        using IDisposable? value = owned;
        return value is not null;
    }
}
