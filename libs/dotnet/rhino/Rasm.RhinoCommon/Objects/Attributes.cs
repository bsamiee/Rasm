using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Objects;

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

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record DecalEdit {
    public sealed record Update(uint Crc, Decal Value) : DecalEdit;

    public sealed record Move(uint Crc, Transform By) : DecalEdit;

    public sealed record Show(uint Crc, bool Visible) : DecalEdit;

    public sealed record Order(uint Crc, int Position) : DecalEdit;

    public sealed record Remove(uint Crc) : DecalEdit;

    public sealed record Cull() : DecalEdit;
}

public sealed record DecalState(uint Crc, Guid Asset, bool Visible);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AttributeEdits {

    // --- [STAGES]

    private static Stage<ObjectAttributes> Stage(RhinoDoc doc, RhinoObject target, bool quiet)
        => new(
            Copy: static live => Products.Transfer(live.Duplicate, static copy => Products.Of(() => copy)),
            Unchanged: static (_, _) => false,
            Commit: (live, staged) => Products.Accepted(() => doc.Objects.ModifyAttributes(target, staged, quiet)).Map(_ => live));

    public static IO<Seq<Guid>> Modify(RhinoDoc doc, Seq<RhinoObject> objects, Func<RhinoObject, Seq<Step<ObjectAttributes>>> steps, bool quiet)
        => objects.Map(target => (Target: target, Steps: steps(target))).Filter(static row => !row.Steps.IsEmpty)
            .Map((row, index) => (from live in IO.lift(() => row.Target.Attributes)
                                  from committed in Edits.Apply(Stage(doc, row.Target, quiet), live, row.Steps)
                                  select row.Target.Id).Bracket()
                .MapFail(error => Fault.Of(RhinoReason.Declined, row.Target.Id, index, error)))
            .TraverseM(static edit => edit).As().OnUiThread();

    // --- [STEPS]

    public static Seq<Step<ObjectAttributes>> UserStrings(HashMap<string, Option<string>> edits)
        => toSeq<(string Key, Option<string> Value)>(edits).Map(static edit => Step.Of<ObjectAttributes>(staged => Conversions.Present(staged.GetUserString(edit.Key)) == edit.Value.Bind(Conversions.Present)
            || edit.Value.Match(Some: text => staged.SetUserString(edit.Key, text), None: () => staged.DeleteUserString(edit.Key)))).Strict();

    public static Step<ObjectAttributes> HiddenInDetails(Seq<Guid> details)
        => Step.Of<ObjectAttributes>(staged => {
            HashSet<Guid> held = toHashSet(staged.GetHideInDetailOverrides());
            HashSet<Guid> wanted = toHashSet(details);
            toSeq(held - wanted).Iter(detail => staged.RemoveHideInDetailOverride(detail));
            toSeq(wanted - held).Iter(detail => staged.AddHideInDetailOverride(detail));
            return toHashSet(staged.GetHideInDetailOverrides()) == wanted;
        });

    public static Step<ObjectAttributes> AddDecal(DecalCreateParams decal)
        => Step.Of<ObjectAttributes>(staged => {
            using Decal? created = Decal.Create(decal);
            return created is not null && staged.Decals.Add(created) is not 0u;
        });

    [SupportedOSPlatform("macos")]
    internal static unsafe IO<Unit> WriteOverride(ObjectAttributes staged, Guid viewport, Option<Guid> mode)
        => IO.lift(() => {
            rasm_rhino_status status = NativeMethods.rasm_rhino_document_override_write((void*)NonConstPointer(staged), viewport, Conversions.Unset(mode));
            GC.KeepAlive(staged);
            return status.ToFin((viewport, mode), unit);
        });

    [SupportedOSPlatform("macos")]
    public static Step<ObjectAttributes> ChangeDecal(DecalEdit edit)
        => Rows.Write<ObjectAttributes>(staged => EditDecal(staged, edit).Map(unit)).Write;

    [SupportedOSPlatform("macos")]
    public static unsafe IO<uint> EditDecal(ObjectAttributes staged, DecalEdit edit)
        => IO.lift(() => {
            rasm_rhino_decal_edit description = edit.Switch(
                update: static row => new rasm_rhino_decal_edit { operation = rasm_rhino_decal_operation.update, crc = row.Crc, decal = (void*)get_DecalIntPtr(row.Value) },
                move: static row => new rasm_rhino_decal_edit { operation = rasm_rhino_decal_operation.transform, crc = row.Crc, transform = row.By },
                show: static row => new rasm_rhino_decal_edit { operation = rasm_rhino_decal_operation.show, crc = row.Crc, visible = row.Visible ? (byte)1 : (byte)0 },
                order: static row => new rasm_rhino_decal_edit { operation = rasm_rhino_decal_operation.order, crc = row.Crc, position = row.Position },
                remove: static row => new rasm_rhino_decal_edit { operation = rasm_rhino_decal_operation.remove, crc = row.Crc },
                cull: static _ => new rasm_rhino_decal_edit { operation = rasm_rhino_decal_operation.cull });
            uint crc = 0;
            rasm_rhino_status status = NativeMethods.rasm_rhino_document_attributes_edit((void*)NonConstPointer(staged), &description, &crc);
            GC.KeepAlive(edit);
            GC.KeepAlive(staged);
            return status.ToFin(edit, crc);
        }).OnUiThread();

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Seq<DecalState>> Decals(ObjectAttributes attributes)
        => IO.lift(() => DocumentRows.Read<Seq<DecalState>>(nameof(Decals), context => {
            rasm_rhino_status status = NativeMethods.rasm_rhino_document_decals_read((void*)ConstPointer(attributes), (void*)context, &ReceiveDecals);
            GC.KeepAlive(attributes);
            return status;
        })).OnUiThread();

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveDecals(void* context, rasm_rhino_decal_state* rows, nuint count)
        => DocumentRows.Receive(context, () => LanguageExt.Seq.createRange(new ReadOnlySpan<rasm_rhino_decal_state>(rows, checked((int)count)))
            .Map(static row => new DecalState(row.crc, row.asset, row.visible is not 0)).Strict());

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(CommonObject attributes);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    internal static extern nint NonConstPointer(CommonObject staged);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint get_DecalIntPtr(Decal decal);

    public static Step<ObjectAttributes> AddMaterialRef(Guid plugIn, ObjectMaterialSource source, Guid frontId, int frontIndex, Guid backId, int backIndex)
        => Step.Of<ObjectAttributes>(staged => {
            using MaterialRef? created = staged.MaterialRefs.Create(new MaterialRefCreateParams {
                PlugInId = plugIn, MaterialSource = source, FrontFaceMaterialId = frontId, FrontFaceMaterialIndex = frontIndex, BackFaceMaterialId = backId, BackFaceMaterialIndex = backIndex,
            });
            Optional(created).Iter(held => staged.MaterialRefs.Add(plugIn, held));
            return created is not null;
        });

    // --- [FACTS]

    extension(ObjectAttributes attributes) {
        public bool HasCustomLinetype {
            get {
                using Linetype? held = attributes.GetCustomLinetype();
                return held is not null;
            }
        }

        public bool HasCustomSectionStyle {
            get {
                using SectionStyle? held = attributes.GetCustomSectionStyle();
                return held is not null;
            }
        }

        public bool HasCustomMeshing {
            get {
                using MeshingParameters? held = attributes.CustomMeshingParameters;
                return held is not null;
            }
        }

        public Seq<MeshModifier> MeshModifiers {
            get {
                File3dmMeshModifiers held = attributes.File3dmMeshModifiers;
                return toSeq(MeshModifier.Items).Filter(modifier => modifier.IsAttached(held)).Strict();
            }
        }

        public Option<(Seq<Guid> Viewports, bool Active)> ActiveInViewports
            => Conversions.Present(attributes.GetActiveInViewportOverrides(out Guid[] ids, out bool active), (Viewports: Conversions.Rows(ids), Active: active));

        public Option<bool> ActiveInViewport(Guid viewport) => Conversions.Present(attributes.HasActiveInViewportOverride(viewport, out bool active), active);
    }

    extension(Decal decal) {
        public Interval HorizontalSweep {
            get {
                decal.HorzSweep(out double start, out double end);
                return new(start, end);
            }
        }

        public Interval VerticalSweep {
            get {
                decal.VertSweep(out double start, out double end);
                return new(start, end);
            }
        }

        public (Interval U, Interval V) UvBounds {
            get {
                decal.GetUVBounds(out double minU, out double minV, out double maxU, out double maxV);
                return (new(minU, maxU), new(minV, maxV));
            }
        }
    }
}
