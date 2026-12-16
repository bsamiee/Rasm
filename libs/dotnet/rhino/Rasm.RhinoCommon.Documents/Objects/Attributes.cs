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

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record DecalEdit {
    public sealed record Add(DecalCreateParams Value) : DecalEdit;

    public sealed record Update(uint Crc, Decal Value) : DecalEdit;

    public sealed record Move(uint Crc, Transform By) : DecalEdit;

    public sealed record Show(uint Crc, bool Visible) : DecalEdit;

    public sealed record Order(uint Crc, int Position) : DecalEdit;

    public sealed record Remove(uint Crc) : DecalEdit;

    public sealed record Cull : DecalEdit;
}

public sealed record DecalState(uint Crc, Guid Texture, bool Visible, Interval Horizontal, Interval Vertical, (Interval U, Interval V) Bounds) {
    public static IO<Seq<DecalState>> Read(ObjectAttributes attributes)
        => Products.Acquired(IO.lift(() => toSeq(attributes.Decals).Strict())).Map(static decals => decals.Map(Of).Strict()).Bracket();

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

    public static Step<ObjectAttributes> DisplayMode(Option<Guid> mode, Option<Guid> viewport = default)
        => Step.Then<ObjectAttributes>(staged => (mode.IsSome, viewport.IsSome) switch {
            (true, _) => IO.lift(() => Conversions.Required(DisplayModeDescription.GetDisplayMode(Conversions.Unset(mode)), subject: mode))
                .Bind(description => IO.lift(() => viewport.Match(
                    Some: held => { staged.SetDisplayModeOverride(description, held); },
                    None: () => { staged.SetDisplayModeOverride(description); })))
                .Map(_ => staged),
            (false, true) => IO.lift(() => staged.RemoveDisplayModeOverride(Conversions.Unset(viewport))).Map(_ => staged),
            (false, false) => IO.lift(() => Restaged(staged, nameof(DisplayMode), static (archive, rows) => DocumentNative.rasm_rhino_default_override_remove(archive, rows))).OnMainThread,
        }) with {
            Holds = Some<Func<ObjectAttributes, bool>>(staged => staged.GetDisplayModeOverride(Conversions.Unset(viewport)) == Conversions.Unset(mode)
                && !(mode.IsSome && viewport.IsSome && staged.GetDisplayModeOverride(Guid.Empty) == Conversions.Unset(mode))),
        };

    public static Step<ObjectAttributes> HiddenInDetails(Seq<Guid> details) {
        HashSet<Guid> wanted = toHashSet(details);
        bool Hidden(ObjectAttributes staged) => toHashSet(staged.GetHideInDetailOverrides()) == wanted;
        return Step.Of<ObjectAttributes>(staged => {
            HashSet<Guid> held = toHashSet(staged.GetHideInDetailOverrides());
            toSeq(held - wanted).Iter(detail => staged.RemoveHideInDetailOverride(detail));
            toSeq(wanted - held).Iter(detail => staged.AddHideInDetailOverride(detail));
            return Hidden(staged);
        }) with { Holds = Some(Hidden) };
    }

    public static Step<ObjectAttributes> Text(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => UserText.Staged<ObjectAttributes>(edits, static attributes => attributes);

    public static Step<ObjectAttributes> Material(MaterialRefCreateParams material)
        => Step.Write<ObjectAttributes>(staged => use(Products.Of(() => staged.MaterialRefs.Create(material)))
            .Bind(created => IO.lift(() => staged.MaterialRefs.Add(material.PlugInId, created)))
            .Bracket());

    public static unsafe Step<ObjectAttributes> Decals(DecalEdit edit)
        => Step.Then<ObjectAttributes>(staged => edit switch {
            DecalEdit.Add add => use(Products.Of(() => Rhino.Render.Decal.Create(add.Value)))
                .Bind(created => Products.Accepted(() => staged.Decals.Add(created) is not 0u))
                .Bracket()
                .Map(_ => staged),
            DecalEdit.Remove remove => Products.Acquired(IO.lift(() => toSeq(staged.Decals).Strict()))
                .Bind(decals => IO.lift(() => Conversions.Required(decals.Find(decal => unchecked((uint)decal.CRC) == remove.Crc), subject: remove.Crc)))
                .Bind(found => Products.Accepted(() => staged.Decals.Remove(found)))
                .Bracket()
                .Map(_ => staged),
            DecalEdit.Update update => Edited(staged, edit, new() {
                kind = rasm_rhino_decal_edit_kind.update, crc = update.Crc, data = new() { decal = (void*)update.Value.ConstPointer() },
            }),
            DecalEdit.Move move => Edited(staged, edit, new() { kind = rasm_rhino_decal_edit_kind.transform, crc = move.Crc, data = new() { transform = move.By } }),
            DecalEdit.Show show => Edited(staged, edit, new() { kind = rasm_rhino_decal_edit_kind.show, crc = show.Crc, data = new() { visible = show.Visible } }),
            DecalEdit.Order order => Edited(staged, edit, new() { kind = rasm_rhino_decal_edit_kind.order, crc = order.Crc, data = new() { position = order.Position } }),
            DecalEdit.Cull => Edited(staged, edit, new() { kind = rasm_rhino_decal_edit_kind.cull }),
        });

    // --- [NATIVE]

    private static unsafe IO<ObjectAttributes> Edited(ObjectAttributes staged, DecalEdit edit, rasm_rhino_decal_edit description)
        => IO.lift(() => Restaged(staged, edit, (archive, rows) => {
            rasm_rhino_decal_edit lowered = description;
            uint crc = 0u;
            return DocumentNative.rasm_rhino_decal_edit_apply(archive, &lowered, &crc, rows);
        })).OnMainThread;

    private static unsafe Fin<ObjectAttributes> Restaged(ObjectAttributes staged, object subject, Func<rasm_rhino_archive, rasm_rhino_rows, rasm_rhino_status> edit)
        => Native.Archived(Some(staged), archive => Native.Rows<rasm_rhino_archive, Fin<ObjectAttributes>>(
                subject, Native.Unarchived<ObjectAttributes>, rows => edit(archive, *rows), staged, subject))
            .Bind(static rows => rows)
            .Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, subject)))
            .Bind(static edited => edited);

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

    private static bool Held(IDisposable? owned) => Optional(owned).Iter(static held => held.Dispose()).Return(owned is not null);
}
