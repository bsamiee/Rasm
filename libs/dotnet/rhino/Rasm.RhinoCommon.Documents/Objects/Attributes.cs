using System.Drawing;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class MeshModifier {
    public static readonly MeshModifier Displacement = new(static modifiers => modifiers.Displacement is not null);
    public static readonly MeshModifier EdgeSoftening = new(static modifiers => modifiers.EdgeSoftening is not null);
    public static readonly MeshModifier Thickening = new(static modifiers => modifiers.Thickening is not null);
    public static readonly MeshModifier CurvePiping = new(static modifiers => modifiers.CurvePiping is not null);
    public static readonly MeshModifier ShutLining = new(static modifiers => modifiers.ShutLining is not null);

    [UseDelegateFromConstructor]
    public partial bool IsAttached(File3dmMeshModifiers modifiers);
}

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

    public static IO<Seq<DecalState>> Read(ObjectAttributes attributes)
        => Scopes.Acquired(IO.lift(() => toSeq(attributes.Decals).Strict())).Map(static decals => decals.Map(Of).Strict()).Bracket().OnMainThread;

    private static DecalState Of(Decal decal) {
        decal.HorzSweep(out double horizontalStart, out double horizontalEnd);
        decal.VertSweep(out double verticalStart, out double verticalEnd);
        decal.GetUVBounds(out double minU, out double minV, out double maxU, out double maxV);
        return new(unchecked((uint)decal.CRC), decal.TextureInstanceId, decal.IsVisible, new(horizontalStart, horizontalEnd), new(verticalStart, verticalEnd),
            (new(minU, maxU), new(minV, maxV))) {
            Mapping = decal.Mapping,
            Projection = decal.Projection,
            MapToInside = decal.MapToInside,
            Transparency = decal.Transparency,
            Origin = decal.Origin,
            VectorUp = decal.VectorUp,
            VectorAcross = decal.VectorAcross,
            Radius = decal.Radius,
            Height = decal.Height,
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Attributes {
    public static IO<HashMap<Option<Guid>, Guid>> DisplayModeOverrides(ObjectAttributes attributes)
        => IO.lift(() => ReadDisplayModeOverrides(attributes)).OnMainThread;

    public static IO<HashMap<Guid, HashMap<Option<Guid>, Guid>>> DisplayModeOverrides(RhinoDoc doc, Seq<Guid> objects)
        => IO.lift(() => {
            Seq<RhinoObject> found = objects.Choose(id => Optional(doc.Objects.FindId(id))).Strict();
            return Listed(found.Map(static item => item.Attributes).Strict())
                .Map(rows => toHashMap(rows.AsIterable().Map(row => (found[row.Key].Id, row.Value))));
        }).OnMainThread;

    internal static Fin<HashMap<Option<Guid>, Guid>> ReadDisplayModeOverrides(ObjectAttributes attributes)
        => Native.Available
            ? Listed([attributes]).Map(static rows => rows.Find(0).IfNone(HashMap<Option<Guid>, Guid>()))
            : Conversions.Present(attributes.GetDisplayModeOverride(Guid.Empty))
                .Match(
                    Some: static mode => HashMap((Option<Guid>.None, mode)),
                    None: static () => HashMap<Option<Guid>, Guid>());

    private static Fin<HashMap<int, HashMap<Option<Guid>, Guid>>> Listed(Seq<ObjectAttributes> attributes)
        => Native.Pinned(attributes.Map(static held => Native.ConstPointer(held)).Strict(), pointers =>
                Native.Rows<rhino_display_mode_override, (int Attributes, Option<Guid> Viewport, Guid Mode)>(
                    nameof(DisplayModeOverrides), static row => (checked((int)row.attributes), Conversions.Present(row.viewport), row.mode),
                    rows => DocumentNative.rhino_attributes_display_modes_read((ON_3dmObjectAttributes**)pointers, (nuint)attributes.Count, *rows), attributes))
            .Map(static rows => toHashMap(rows.GroupBy(static row => row.Attributes)
                .Select(static held => (held.Key, toHashMap(held.Select(static row => (row.Viewport, row.Mode)))))));

    public static IO<uint> EditDecal(ObjectAttributes staged, DecalEdit edit) {
        IO<uint> Apply(Func<rhino_decal_edit> change)
            => IO.lift(() => Native.Value<uint>(edit, crc => {
                rhino_decal_edit description = change();
                return DocumentNative.rhino_attributes_decal_edit_apply((ON_3dmObjectAttributes*)Native.NonConstPointer(staged), &description, crc);
            }, staged, edit));

        return (edit switch {
            DecalEdit.Add add => use(Calls.Of(() => Decal.Create(add.Value)))
                .Bind(created => IO.lift(() => {
                    uint crc = staged.Decals.Add(created);
                    return Fault.Unless(crc is not 0u, RhinoReason.Declined, add).Map(_ => crc);
                }))
                .Bracket(),
            DecalEdit.Clear => IO.lift(() => {
                staged.Decals.RemoveAllDecals();
                return 0u;
            }),
            DecalEdit.Remove remove => Scopes.Acquired(IO.lift(() => toSeq(staged.Decals).Strict()))
                .Bind(decals => IO.lift(() => decals.Find(decal => unchecked((uint)decal.CRC) == remove.Crc).ToFin(Fault.Of(RhinoReason.Missing, remove.Crc))
                    .Bind(decal => Fault.Unless(staged.Decals.Remove(decal), RhinoReason.Declined, remove.Crc))))
                .Bracket()
                .Map(static _ => 0u),
            DecalEdit.Update update => Apply(() => new() {
                kind = rhino_decal_edit_kind.update, crc = update.Crc, data = new() { decal = (ON_Decal*)update.Value.ConstPointer() },
            }),
            DecalEdit.Move move => Apply(() => new() { kind = rhino_decal_edit_kind.transform, crc = move.Crc, data = new() { transform = move.By } }),
            DecalEdit.Show show => Apply(() => new() { kind = rhino_decal_edit_kind.show, crc = show.Crc, data = new() { visible = show.Visible } }),
            DecalEdit.Order order => Apply(() => new() { kind = rhino_decal_edit_kind.order, crc = order.Crc, data = new() { position = order.Position } }),
            DecalEdit.Cull => Apply(static () => new() { kind = rhino_decal_edit_kind.cull }),
        }).OnMainThread;
    }
}

public static unsafe class AttributeSteps {

    // --- [STYLING]

    public static Step<ObjectAttributes> Color(Sourced<ObjectColorSource, Color> color)
        => Choice(color, ObjectColorSource.ColorFromObject,
            static row => (row.ColorSource, row.ObjectColor), static (row, next) => (row.ColorSource, row.ObjectColor) = next);

    public static Step<ObjectAttributes> PlotColor(Sourced<ObjectPlotColorSource, Color> color)
        => Choice(color, ObjectPlotColorSource.PlotColorFromObject,
            static row => (row.PlotColorSource, row.PlotColor), static (row, next) => (row.PlotColorSource, row.PlotColor) = next);

    public static Step<ObjectAttributes> PlotWeight(Sourced<ObjectPlotWeightSource, PlotWeight> weight)
        => Choice(weight, ObjectPlotWeightSource.PlotWeightFromObject,
            static row => (row.PlotWeightSource, Tables.PlotWeight.FromHost(row.PlotWeight)),
            static (row, next) => (row.PlotWeightSource, row.PlotWeight) = (next.Source, next.Value.ToHost()));

    private static Step<ObjectAttributes> Choice<TSource, T>(
        Sourced<TSource, T> choice, TSource own, Func<ObjectAttributes, (TSource Source, T Value)> read, Action<ObjectAttributes, (TSource Source, T Value)> write)
        where TSource : struct, Enum where T : notnull
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => choice.Over(read(staged), own)).Bind(next => IO.lift(() => write(staged, next)))) with {
            Holds = Some<Func<ObjectAttributes, bool>>(row => choice.Matches(read(row), own)),
        };

    public static Step<ObjectAttributes> Linetype(RhinoDoc doc, LinetypeRef linetype)
        => Step.Write<ObjectAttributes>(staged => linetype.Apply(doc, staged));

    public static Step<ObjectAttributes> LinetypeScale(double scale)
        => Step.Set<ObjectAttributes, double>(static row => row.LinetypePatternScale, static (staged, value) => staged.LinetypePatternScale = value,
            Fault.Unless(scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, scale).Map(_ => scale));

    public static Step<ObjectAttributes> SectionStyle(RhinoDoc doc, ObjectSectionStyle style)
        => Step.Write<ObjectAttributes>(staged => style.Apply(doc, staged));

    public static Step<ObjectAttributes> Hatch(HatchAppearance appearance)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => appearance.Apply(staged))) with {
            Holds = Some(appearance.Matches),
        };

    public static Step<ObjectAttributes> Material(RhinoDoc doc, ObjectMaterial material)
        => Step.Write<ObjectAttributes>(staged => material.Apply(doc, staged));

    public static Step<ObjectAttributes> FromParent(RhinoDoc doc, ObjectAttributes parent, Option<Guid> viewport = default)
        => Step.Write<ObjectAttributes>(staged => ResolvedStyle.Inherit(doc, staged, parent, parent, viewport));

    public static Step<ObjectAttributes> ClearRendering()
        => Step.Write<ObjectAttributes>(static staged => IO.lift(staged.ClearRenderingAttributes));

    public static Step<ObjectAttributes> Shadows(bool casts, bool receives)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => {
            staged.CastsShadows = casts;
            staged.ReceivesShadows = receives;
        })) with {
            Holds = Some<Func<ObjectAttributes, bool>>(row => row.CastsShadows == casts && row.ReceivesShadows == receives),
        };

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

    public static Step<ObjectAttributes> MarkupId(Option<Guid> id) {
        Guid wanted = Conversions.Unset(id);
        return Step.Write<ObjectAttributes>(staged => Native.Available
            ? IO.lift(() => Native.Value<byte>(wanted, _ => DocumentNative.rhino_attributes_markup_set((ON_3dmObjectAttributes*)Native.NonConstPointer(staged), wanted), staged)).Map(unit)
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

    public static Step<ObjectAttributes> Text(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => UserText.Staged<ObjectAttributes>(edits, static attributes => attributes);

    // --- [VIEWPORT_OVERRIDES]

    public static Step<ObjectAttributes> DisplayMode(Option<Guid> mode, Option<Guid> viewport = default) {
        Guid id = Conversions.Unset(viewport);
        bool Holds(ObjectAttributes attributes)
            => Native.Available
                ? Attributes.ReadDisplayModeOverrides(attributes).Exists(overrides => overrides.Find(Conversions.Present(id)) == mode)
                : attributes.GetDisplayModeOverride(id) switch {
                    var found when id != Guid.Empty && found != Guid.Empty && found == attributes.GetDisplayModeOverride(Guid.Empty)
                        && attributes.Duplicate() is { } copy && SameAfterRemove(attributes, copy, id) => mode.IsNone,
                    var found => Conversions.Present(found) == mode,
                };

        return Step.Write<ObjectAttributes>(staged => mode.Traverse(static wanted => wanted == Guid.Empty
                ? IO.fail<DisplayModeDescription>(Fault.Of(RhinoReason.Invalid, wanted))
                : use(Calls.Of(() => DisplayModeDescription.GetDisplayMode(wanted)))).As()
            .Bind(description => Native.Available
                ? IO.lift(() => Native.Value<byte>((mode, id), _ => DocumentNative.rhino_attributes_display_mode_set(
                    (ON_3dmObjectAttributes*)Native.NonConstPointer(staged), id, Conversions.Unset(mode)), staged)).Map(unit)
                : description.Match(
                    Some: value => IO.lift(() => {
                        _ = staged.SetDisplayModeOverride(value, id);
                        return Fault.Unless(Holds(staged), RhinoReason.Declined, (mode, id));
                    }),
                    None: () => id == Guid.Empty
                        ? IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, nameof(DisplayMode)))
                        : IO.lift(() => staged.RemoveDisplayModeOverride(id))))
            .Bracket().OnMainThread) with { Holds = Some(Holds) };

        static bool SameAfterRemove(ObjectAttributes original, ObjectAttributes copy, Guid viewportId) {
            using ObjectAttributes held = copy;
            held.RemoveDisplayModeOverride(viewportId);
            return ComponentContent.Same(original, held);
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
