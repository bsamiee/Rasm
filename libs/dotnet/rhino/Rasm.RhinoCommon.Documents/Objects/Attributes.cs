using System.Runtime.CompilerServices;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Styling;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.Runtime;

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
    public DecalMapping Mapping { get; init; }

    public DecalProjection Projection { get; init; }

    public bool MapToInside { get; init; }

    public double Transparency { get; init; }

    public Point3d Origin { get; init; }

    public Vector3d VectorUp { get; init; }

    public Vector3d VectorAcross { get; init; }

    public double Radius { get; init; }

    public double Height { get; init; }

    public Interval Latitude { get; init; }

    public Interval Longitude { get; init; }

    public static IO<Seq<DecalState>> Read(ObjectAttributes attributes)
        => Scopes.Acquired(IO.lift(() => toSeq(attributes.Decals).Strict())).Map(static decals => decals.Map(Of).Strict()).Bracket();

    private static DecalState Of(Decal decal) {
        decal.HorzSweep(out double horizontalStart, out double horizontalEnd);
        decal.VertSweep(out double verticalStart, out double verticalEnd);
        decal.GetUVBounds(out double minU, out double minV, out double maxU, out double maxV);
        return new(unchecked((uint)decal.CRC), decal.TextureInstanceId, decal.IsVisible, new(horizontalStart, horizontalEnd), new(verticalStart, verticalEnd),
            (new(minU, maxU), new(minV, maxV))) {
            Mapping = decal.DecalMapping,
            Projection = decal.DecalProjection,
            MapToInside = decal.MapToInside,
            Transparency = decal.Transparency,
            Origin = decal.Origin,
            VectorUp = decal.VectorUp,
            VectorAcross = decal.VectorAcross,
            Radius = decal.Radius,
            Height = decal.Height,
            Latitude = new(decal.StartLatitude, decal.EndLatitude),
            Longitude = new(decal.StartLongitude, decal.EndLongitude),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Attributes {
    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    internal static extern nint ConstPointer(CommonObject value);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "NonConstPointer")]
    internal static extern nint NonConstPointer(CommonObject value);

    public static IO<HashMap<Option<Guid>, Guid>> DisplayModeOverrides(ObjectAttributes attributes)
        => IO.lift(() => ReadDisplayModeOverrides(attributes)).OnMainThread;

    internal static Fin<HashMap<Option<Guid>, Guid>> ReadDisplayModeOverrides(ObjectAttributes attributes)
        => Native.Available
            ? Native.Rows<rhino_display_mode_entry, (Option<Guid> Viewport, Guid Mode)>(
                    nameof(DisplayModeOverrides),
                    static entry => (Conversions.Present(entry.viewport), entry.mode),
                    rows => DocumentNative.rhino_attributes_display_modes_read((void*)ConstPointer(attributes), *rows),
                    attributes)
                .Map(static pairs => toHashMap(pairs))
            : Conversions.Present(attributes.GetDisplayModeOverride(Guid.Empty))
                .Match(
                    Some: static mode => HashMap((Option<Guid>.None, mode)),
                    None: static () => HashMap<Option<Guid>, Guid>());

    public static IO<uint> EditDecal(ObjectAttributes staged, DecalEdit edit)
        => edit switch {
            DecalEdit.Add add => use(Calls.Of(() => Decal.Create(add.Value)))
                .Bind(created => IO.lift(() => {
                    uint crc = staged.Decals.Add(created);
                    return Fault.Unless(crc is not 0u, RhinoReason.Declined, add).Map(_ => crc);
                }))
                .Bracket(),
            DecalEdit.Clear => IO.lift(staged.Decals.RemoveAllDecals).Map(static _ => 0u),
            DecalEdit.Remove remove => Scopes.Acquired(IO.lift(() => toSeq(staged.Decals).Strict()))
                .Bind(decals => IO.lift(() => decals.Find(decal => unchecked((uint)decal.CRC) == remove.Crc).ToFin(Fault.Of(RhinoReason.Missing, remove.Crc))
                    .Bind(decal => Fault.Unless(staged.Decals.Remove(decal), RhinoReason.Declined, remove.Crc))))
                .Bracket()
                .Map(static _ => 0u),
            DecalEdit.Update update => EditNativeDecal(staged, edit, new() {
                kind = rhino_decal_edit_kind.update, crc = update.Crc, data = new() { decal = (void*)update.Value.ConstPointer() },
            }, update.Value),
            DecalEdit.Move move => EditNativeDecal(staged, edit, new() { kind = rhino_decal_edit_kind.transform, crc = move.Crc, data = new() { transform = move.By } }),
            DecalEdit.Show show => EditNativeDecal(staged, edit, new() { kind = rhino_decal_edit_kind.show, crc = show.Crc, data = new() { visible = show.Visible } }),
            DecalEdit.Order order => EditNativeDecal(staged, edit, new() { kind = rhino_decal_edit_kind.order, crc = order.Crc, data = new() { position = order.Position } }),
            DecalEdit.Cull => EditNativeDecal(staged, edit, new() { kind = rhino_decal_edit_kind.cull }),
        };

    private static IO<uint> EditNativeDecal(ObjectAttributes staged, DecalEdit edit, rhino_decal_edit description, object? keepAlive = null)
        => IO.lift(() => Native.Value<uint>(edit, crc => {
            rhino_decal_edit lowered = description;
            return DocumentNative.rhino_attributes_decal_edit((void*)NonConstPointer(staged), &lowered, crc);
        }, staged, keepAlive)).OnMainThread;
}

public static unsafe class AttributeSteps {

    // --- [STYLING]

    public static Step<ObjectAttributes> Color(DisplayColor color)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => color.Apply(staged))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(color.Matches),
        };

    public static Step<ObjectAttributes> PlotColor(PlotColor color)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => color.Apply(staged))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(color.Matches),
        };

    public static Step<ObjectAttributes> PlotWeight(PlotWeightChannel weight)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => weight.Apply(staged))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(row => PlotWeightChannel.Of(row) == weight),
        };

    public static Step<ObjectAttributes> Linetype(RhinoDoc doc, LinetypeChannel channel)
        => Step.Write<ObjectAttributes>(staged => channel.Apply(doc, staged));

    public static Step<ObjectAttributes> LinetypeScale(double scale)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => Fault.Unless(scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, scale).Map(_ => {
            staged.LinetypePatternScale = scale;
            return unit;
        }))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(row => row.LinetypePatternScale == scale),
        };

    public static Step<ObjectAttributes> SectionStyle(RhinoDoc doc, SectionStyleChannel channel)
        => Step.Write<ObjectAttributes>(staged => channel.Apply(doc, staged));

    public static Step<ObjectAttributes> Hatch(HatchAppearance appearance)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => appearance.Apply(staged))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(appearance.Matches),
        };

    public static Step<ObjectAttributes> Material(RhinoDoc doc, MaterialLink link)
        => Step.Write<ObjectAttributes>(staged => link.Apply(doc, staged));

    public static Step<ObjectAttributes> ClearRendering()
        => Step.Write<ObjectAttributes>(static staged => IO.lift(staged.ClearRenderingAttributes));

    public static Step<ObjectAttributes> Shadows(bool casts, bool receives)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => {
            staged.CastsShadows = casts;
            staged.ReceivesShadows = receives;
        })) with {
            Holds = Some<Func<ObjectAttributes, bool>>(row => row.CastsShadows == casts && row.ReceivesShadows == receives),
        };

    // --- [IDENTITY]

    public static Step<ObjectAttributes> Layer(RhinoDoc doc, ComponentRef<Layer> layer)
        => Step.Write<ObjectAttributes>(staged => Layers.Table.Find(doc, layer).Bind(found => IO.lift(() => { staged.LayerIndex = found.Index; })));

    public static Step<ObjectAttributes> Layer(int index)
        => Step.Set<ObjectAttributes, int>(static row => row.LayerIndex, static (row, value) => row.LayerIndex = value, index);

    public static Step<ObjectAttributes> Name(string name)
        => Step.Set<ObjectAttributes, string>(static row => Conversions.Unset(Optional(row.Name)), static (row, value) => row.Name = value, name);

    public static Step<ObjectAttributes> Space(ActiveSpace space)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => Conversions.Known(space).Map(valid => {
            staged.Space = valid;
            return unit;
        }))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(row => row.Space == space),
        };

    public static Step<ObjectAttributes> Mode(ObjectMode mode)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => Conversions.Known(mode).Map(valid => {
            staged.Mode = valid;
            return unit;
        }))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(row => row.Mode == mode),
        };

    public static Step<ObjectAttributes> WireDensity(int density)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => Fault.Unless(density >= -1, RhinoReason.OutOfRange, density).Map(_ => {
            staged.WireDensity = density;
            return unit;
        }))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(row => row.WireDensity == density),
        };

    public static Step<ObjectAttributes> DisplayOrder(int order)
        => Step.Set<ObjectAttributes, int>(static row => row.DisplayOrder, static (row, value) => row.DisplayOrder = value, order);

    public static Step<ObjectAttributes> DetailBackgroundVisible(bool visible)
        => Step.Set<ObjectAttributes, bool>(static row => row.DetailBackgroundVisible, static (row, value) => row.DetailBackgroundVisible = value, visible);

    public static Step<ObjectAttributes> CustomMeshing(Option<MeshingParameters> parameters, bool enabled = true)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => parameters.Match(
            Some: value => {
                staged.CustomMeshingParameters = value;
                staged.EnableCustomMeshingParameters = enabled;
            },
            None: () => {
                staged.CustomMeshingParameters = null;
                staged.EnableCustomMeshingParameters = false;
            })));

    public static Step<ObjectAttributes> ClippingPlaneLabelStyle(SectionLabelStyle style)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => Conversions.Known(style).Map(valid => {
            staged.ClippingPlaneLabelStyle = valid;
            return unit;
        }))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(row => row.ClippingPlaneLabelStyle == style),
        };

    public static Step<ObjectAttributes> MarkupId(Option<Guid> id) {
        Guid wanted = Conversions.Unset(id);
        return Step.Write<ObjectAttributes>(staged => Native.Available
            ? IO.lift(() => Native.Value<byte>(wanted, _ => DocumentNative.rhino_attributes_markup_id_set((void*)Attributes.NonConstPointer(staged), wanted), staged)).Map(unit)
            : IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, nameof(MarkupId)))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(row => row.MarkupId == wanted),
        };
    }

    public static Step<ObjectAttributes> Groups(Seq<int> groupIndices) {
        Seq<int> wanted = groupIndices.Distinct().Strict();
        return Step.Write<ObjectAttributes>(staged => IO.lift(() => Calls.Each(wanted, static (value, index) => Fault.Unless(value >= 0, RhinoReason.OutOfRange, value, index)).Map(_ => {
            staged.RemoveFromAllGroups();
            wanted.Iter(staged.AddToGroup);
            return unit;
        }))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(row => toSeq(row.GetGroupList() ?? []) == wanted),
        };
    }

    // --- [VIEWPORT_OVERRIDES]

    public static Step<ObjectAttributes> DisplayMode(Option<Guid> mode, Option<Guid> viewport = default) {
        Guid id = Conversions.Unset(viewport);
        bool Holds(ObjectAttributes attributes)
            => Native.Available
                ? Attributes.ReadDisplayModeOverrides(attributes).Exists(overrides => overrides.Find(viewport) == mode)
                : attributes.GetDisplayModeOverride(id) switch {
                    var found when id != Guid.Empty && found != Guid.Empty && found == attributes.GetDisplayModeOverride(Guid.Empty)
                        && attributes.Duplicate() is { } copy && SameAfterRemove(attributes, copy, id) => mode.IsNone,
                    var found => Conversions.Present(found) == mode,
                };

        return Step.Write<ObjectAttributes>(staged => mode.Match(
            Some: wanted => IO.lift(() => {
                using DisplayModeDescription? description = DisplayModeDescription.GetDisplayMode(wanted);
                return Conversions.Required(description, subject: wanted).Bind(value => {
                    if (Native.Available)
                        return Native.Value<byte>((wanted, id), _ => DocumentNative.rhino_attributes_display_mode_set(
                            (void*)Attributes.NonConstPointer(staged), id, wanted, remove_default: false), staged).Map(unit);
                    _ = staged.SetDisplayModeOverride(value, id);
                    return Fault.Unless(Holds(staged), RhinoReason.Declined, (wanted, id));
                });
            }),
            None: () => Native.Available
                ? IO.lift(() => Native.Value<byte>((nameof(DisplayMode), id), _ => DocumentNative.rhino_attributes_display_mode_set(
                    (void*)Attributes.NonConstPointer(staged), id, Guid.Empty, remove_default: id == Guid.Empty), staged)).Map(unit)
                : id == Guid.Empty
                    ? IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, nameof(DisplayMode)))
                    : IO.lift(() => staged.RemoveDisplayModeOverride(id)))) with { Holds = Some(Holds) };

        static bool SameAfterRemove(ObjectAttributes original, ObjectAttributes copy, Guid viewportId) {
            using ObjectAttributes held = copy;
            held.RemoveDisplayModeOverride(viewportId);
            return EditStage.Same(original, held);
        }
    }

    public static Step<ObjectAttributes> HiddenInDetails(Seq<Guid> details) {
        HashSet<Guid> wanted = toHashSet(details);
        static HashSet<Guid> Hidden(ObjectAttributes attributes) => toHashSet(attributes.GetHideInDetailOverrides());
        bool Holds(ObjectAttributes attributes) => Hidden(attributes) == wanted;
        return Step.Write<ObjectAttributes>(staged => IO.lift(() => {
            _ = (Hidden(staged) - wanted).Iter(id => _ = staged.RemoveHideInDetailOverride(id));
            _ = (wanted - Hidden(staged)).Iter(id => _ = staged.AddHideInDetailOverride(id));
            return Fault.Unless(Holds(staged), RhinoReason.Declined, wanted);
        })) with { Holds = Some(Holds) };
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

    public static Step<ObjectAttributes> Decals(DecalEdit edit)
        => Step.Write<ObjectAttributes>(staged => Attributes.EditDecal(staged, edit).Map(unit));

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
