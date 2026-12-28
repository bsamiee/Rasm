using System.Drawing;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record DecalEdit {
    public sealed record Add(DecalCreateParams Value) : DecalEdit;

    public sealed record Update(int Crc, Decal Value) : DecalEdit;

    public sealed record Move(int Crc, Transform By) : DecalEdit;

    public sealed record Show(int Crc, bool Visible) : DecalEdit;

    public sealed record Order(int Crc, int Position) : DecalEdit;

    public sealed record Remove(int Crc) : DecalEdit;

    public sealed record Cull : DecalEdit;

    public sealed record Clear : DecalEdit;
}

public readonly union Sourced<TSource, T>(TSource, T) where TSource : struct, Enum where T : notnull {
    internal static Sourced<TSource, T> Of((TSource Source, T Value) held, TSource own)
        => Conversions.Same(held.Source, own) ? held.Value : held.Source;

    internal bool Matches((TSource Source, T Value) held, TSource own)
        => this switch {
            TSource source => Conversions.Same(held.Source, source),
            T value => Conversions.Same(held.Source, own) && Conversions.Same(held.Value, value),
        };

    internal Fin<(TSource Source, T Value)> Over((TSource Source, T Value) held, TSource own)
        => this switch {
            TSource source => Conversions.Known(source).Map(known => (known, held.Value)),
            T value => Fin.Succ((own, value)),
        };
}

public readonly union ObjectSectionStyle(ObjectSectionAttributesSource, ComponentRef<SectionStyle>, SectionStyle) {
    public static IO<ObjectSectionStyle> Read(ObjectAttributes attributes)
        => Scopes.Acquired(IO.lift(() => Optional(attributes.GetCustomSectionStyle()))).Map(custom =>
            (custom.Map<ObjectSectionStyle>(static style => style)
                || Conversions.Present(attributes.SectionStyleIndex)
                    .Filter(_ => attributes.SectionAttributesSource is ObjectSectionAttributesSource.FromObject)
                    .Map<ObjectSectionStyle>(static index => new ComponentRef<SectionStyle>(index)))
            .IfNone(() => attributes.SectionAttributesSource));

    internal IO<Unit> Apply(RhinoDoc doc, ObjectAttributes staged) {
        return this switch {
            ObjectSectionAttributesSource source => IO.lift(Conversions.Known(source)).Bind(known => Listed(known, RhinoMath.UnsetIntIndex)),
            ComponentRef<SectionStyle> address => SectionStyles.Table.Find(doc, address).Bind(row => Listed(ObjectSectionAttributesSource.FromObject, row.Index)),
            SectionStyle custom => Listed(ObjectSectionAttributesSource.FromObject, RhinoMath.UnsetIntIndex) >> IO.lift(() => staged.SetCustomSectionStyle(custom)),
        };

        IO<Unit> Listed(ObjectSectionAttributesSource source, int index)
            => IO.lift(() => {
                staged.RemoveCustomSectionStyle();
                (staged.SectionAttributesSource, staged.SectionStyleIndex) = (source, index);
            });
    }
}

public readonly union ObjectMaterial(ObjectMaterialSource, ComponentRef<Material>, Guid) {
    public static IO<ObjectMaterial> Read(RhinoObject owner)
        => IO.lift(ObjectMaterial () => owner.Attributes.MaterialSource switch {
            ObjectMaterialSource.MaterialFromObject =>
                (Optional(owner.RenderMaterial).Map<ObjectMaterial>(static material => material.Id)
                    || Conversions.Present(owner.Attributes.MaterialIndex).Map<ObjectMaterial>(static index => new ComponentRef<Material>(index)))
                .IfNone(static () => ObjectMaterialSource.MaterialFromObject),
            ObjectMaterialSource.MaterialFromLayer or ObjectMaterialSource.MaterialFromParent => owner.Attributes.MaterialSource,
        }).OnMainThread;

    public static IO<HashMap<ComponentIndex, Guid>> Assignments(RhinoObject owner, ComponentIndex part)
        => IO.lift(() => toHashMap((part.IsSet switch {
            true => Seq(part),
            false => part.Cons(Conversions.Rows(owner.SubobjectMaterialComponents)),
        }).Choose(component => Optional(owner.GetRenderMaterial(component)).Map(material => (component, material.Id))))).OnMainThread;

    internal IO<Unit> Apply(RhinoDoc doc, ObjectAttributes staged) {
        return this switch {
            ObjectMaterialSource source => IO.lift(Conversions.Known(source)).Bind(known => Listed(known, -1)),
            ComponentRef<Material> address => address.Find(doc.Materials).Bind(row => Listed(ObjectMaterialSource.MaterialFromObject, row.Index)),
            Guid content => IO.lift(() => Conversions.Required(doc.RenderMaterials.Find(content), subject: content)).Bind(material =>
                toSeq(doc.Materials).Find(row => !row.IsDeleted && row.RenderMaterialInstanceId == content).Match(
                    Some: row => Listed(ObjectMaterialSource.MaterialFromObject, row.Index),
                    None: () => IO.lift(() => {
                        staged.MaterialIndex = -1;
                        staged.RenderMaterial = material;
                        return Fault.Unless(staged.MaterialIndex >= 0, RhinoReason.Declined, content);
                    }))),
        };

        IO<Unit> Listed(ObjectMaterialSource source, int index) => IO.lift(() => { (staged.MaterialSource, staged.MaterialIndex) = (source, index); });
    }
}

public sealed record HatchAppearance(
    Option<Color> BackgroundDisplay = default,
    Option<Color> BackgroundPrint = default,
    bool BoundaryVisible = false,
    Option<Sourced<ItemColorSource, Color>> BoundaryColor = default,
    Option<Sourced<ItemColorSource, Color>> BoundaryPlotColor = default,
    Option<PlotWeight> BoundaryWeight = default) {
    public static HatchAppearance Of(ObjectAttributes attributes)
        => new(
            Conversions.Present(attributes.HatchBackgroundFillColor),
            Conversions.Present(attributes.HatchBackgroundFillPrintColor),
            attributes.HatchBoundaryVisible,
            Sourced<ItemColorSource, Color>.Of(Display(attributes), ItemColorSource.ColorCustom),
            Sourced<ItemColorSource, Color>.Of(Print(attributes), ItemColorSource.ColorCustom),
            PlotWeight.FromSection(attributes.HatchBoundaryPlotWeightMillimeters));

    public bool Matches(ObjectAttributes row)
        => Filled(BackgroundDisplay, row.HatchBackgroundFillColor)
            && Filled(BackgroundPrint, row.HatchBackgroundFillPrintColor)
            && row.HatchBoundaryVisible == BoundaryVisible
            && BoundaryColor.ForAll(color => color.Matches(Display(row), ItemColorSource.ColorCustom))
            && BoundaryPlotColor.ForAll(color => color.Matches(Print(row), ItemColorSource.ColorCustom))
            && PlotWeight.FromSection(row.HatchBoundaryPlotWeightMillimeters) == BoundaryWeight;

    internal Fin<Unit> Apply(ObjectAttributes staged)
        => (BoundaryColor.Traverse(color => color.Over(Display(staged), ItemColorSource.ColorCustom)).As(),
            BoundaryPlotColor.Traverse(color => color.Over(Print(staged), ItemColorSource.ColorCustom)).As())
            .Apply((display, print) => {
                staged.HatchBackgroundFillColor = BackgroundDisplay.IfNone(Color.Transparent);
                staged.HatchBackgroundFillPrintColor = BackgroundPrint.IfNone(Color.Transparent);
                staged.HatchBoundaryVisible = BoundaryVisible;
                display.Iter(next => (staged.HatchBoundaryColorSource, staged.HatchBoundaryColor) = next);
                print.Iter(next => (staged.HatchBoundaryPlotColorSource, staged.HatchBoundaryPlotColor) = next);
                staged.HatchBoundaryPlotWeightMillimeters = PlotWeight.ToSection(BoundaryWeight);
                return unit;
            }).As();

    private static bool Filled(Option<Color> wanted, Color held) => wanted.Map(static color => color.ToArgb()) == Conversions.Present(held).Map(static color => color.ToArgb());

    private static (ItemColorSource, Color) Display(ObjectAttributes row) => (row.HatchBoundaryColorSource, row.HatchBoundaryColor);

    private static (ItemColorSource, Color) Print(ObjectAttributes row) => (row.HatchBoundaryPlotColorSource, row.HatchBoundaryPlotColor);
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

    internal static Fin<uint> Edit(ObjectAttributes staged, object subject, rhino_attributes_edit edit)
        => Native.Value<uint>(subject, crc => Native.Sent<rhino_attributes_edit, rhino_status>(edit,
            stated => DocumentNative.rhino_attributes_edit_apply((ON_3dmObjectAttributes*)Native.NonConstPointer(staged), stated, crc)), staged, subject);

    public static IO<int> EditDecal(ObjectAttributes staged, DecalEdit edit) {
        IO<int> Apply(rhino_attributes_edit_kind kind, int crc, rhino_attributes_edit_data data)
            => IO.lift(() => Edit(staged, edit, new() { kind = kind, decal_crc = unchecked((uint)crc), data = data }).Map(static made => unchecked((int)made)));

        return (edit switch {
            DecalEdit.Add add => use(Calls.Of(() => Decal.Create(add.Value)))
                .Bind(created => IO.lift(() => {
                    int crc = unchecked((int)staged.Decals.Add(created));
                    return Fault.Unless(crc is not 0, RhinoReason.Declined, add).Map(_ => crc);
                }))
                .Bracket(),
            DecalEdit.Clear => IO.lift(() => {
                staged.Decals.RemoveAllDecals();
                return 0;
            }),
            DecalEdit.Remove remove => Scopes.Acquired(IO.lift(() => toSeq(staged.Decals).Strict()))
                .Bind(decals => IO.lift(() => decals.Find(decal => decal.CRC == remove.Crc).ToFin(Fault.Of(RhinoReason.Missing, remove.Crc))
                    .Bind(decal => Fault.Unless(staged.Decals.Remove(decal), RhinoReason.Declined, remove.Crc))))
                .Bracket()
                .Map(static _ => 0),
            DecalEdit.Update update => Apply(rhino_attributes_edit_kind.decal_update, update.Crc, new() { decal = (ON_Decal*)update.Value.ConstPointer() }),
            DecalEdit.Move move => Apply(rhino_attributes_edit_kind.decal_transform, move.Crc, new() { transform = move.By }),
            DecalEdit.Show show => Apply(rhino_attributes_edit_kind.decal_show, show.Crc, new() { visible = show.Visible }),
            DecalEdit.Order order => Apply(rhino_attributes_edit_kind.decal_order, order.Crc, new() { position = order.Position }),
            DecalEdit.Cull => Apply(rhino_attributes_edit_kind.decal_cull, 0, default),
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
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => choice.Over(read(staged), own)).Bind(next => IO.lift(() => write(staged, next)))) with { Holds = row => choice.Matches(read(row), own) };

    public static Step<ObjectAttributes> Linetype(RhinoDoc doc, LinetypeRef linetype)
        => Step.Write<ObjectAttributes>(staged => linetype.Apply(doc, staged));

    public static Step<ObjectAttributes> SectionStyle(RhinoDoc doc, ObjectSectionStyle style)
        => Step.Write<ObjectAttributes>(staged => style.Apply(doc, staged));

    public static Step<ObjectAttributes> Hatch(HatchAppearance appearance)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => appearance.Apply(staged))) with { Holds = appearance.Matches };

    public static Step<ObjectAttributes> Material(RhinoDoc doc, ObjectMaterial material)
        => Step.Write<ObjectAttributes>(staged => material.Apply(doc, staged));

    public static Step<ObjectAttributes> FromParent(RhinoDoc doc, ObjectAttributes parent, Option<Guid> viewport = default)
        => Step.Write<ObjectAttributes>(staged => ResolvedStyle.Inherit(doc, staged, parent, parent, viewport));

    public static Step<ObjectAttributes> Material(MaterialRefCreateParams material)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => Fault.Unless(material.PlugInId != Guid.Empty, RhinoReason.Invalid, material.PlugInId))
            >> use(Calls.Of(() => staged.MaterialRefs.Create(material)))
            .Bind(created => IO.lift(() => staged.MaterialRefs.Add(material.PlugInId, created)))
            .Bracket());

    public static Step<ObjectAttributes> RemoveMaterial(Guid plugIn)
        => Step.Of<ObjectAttributes>(staged => staged.MaterialRefs.Remove(plugIn)) with { Holds = staged => !staged.MaterialRefs.ContainsKey(plugIn) };

    public static Step<ObjectAttributes> Decals(DecalEdit edit)
        => Step.Write<ObjectAttributes>(staged => Attributes.EditDecal(staged, edit).Map(unit));

    public static Step<ObjectAttributes> CustomMeshing(Option<MeshingParameters> parameters, bool enabled = true)
        => Step.Write<ObjectAttributes>(staged => IO.lift(() => {
            (staged.CustomMeshingParameters, staged.EnableCustomMeshingParameters) = (parameters.ValueUnsafe(), enabled && parameters.IsSome);
        }));

    // --- [IDENTITY]

    public static Step<ObjectAttributes> Layer(RhinoDoc doc, ComponentRef<Layer> layer)
        => Step.Write<ObjectAttributes>(staged => Layers.Table.Find(doc, layer).Bind(found => IO.lift(() => { staged.LayerIndex = found.Index; })));

    public static Step<ObjectAttributes> MarkupId(Option<Guid> id) {
        Guid wanted = Conversions.Unset(id);
        return Step.Write<ObjectAttributes>(staged => Native.Available
            ? IO.lift(() => Attributes.Edit(staged, wanted, new() { kind = rhino_attributes_edit_kind.markup, data = new() { markup = wanted } })).Map(unit)
            : IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, nameof(MarkupId)))) with { Holds = row => row.MarkupId == wanted };
    }

    public static Step<ObjectAttributes> Groups(Seq<int> groupIndices) {
        Seq<int> wanted = groupIndices.Distinct().Strict();
        return Step.Write<ObjectAttributes>(staged => IO.lift(() => Calls.Each(wanted, static (value, index) => Fault.Unless(value >= 0, RhinoReason.OutOfRange, value, index)).Map(_ => {
            staged.RemoveFromAllGroups();
            wanted.Iter(staged.AddToGroup);
            return unit;
        }))) with { Holds = row => toSeq(row.GetGroupList() ?? []) == wanted };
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
                ? IO.lift(() => Attributes.Edit(staged, (mode, id), new() {
                    kind = rhino_attributes_edit_kind.display_mode, data = new() { display_mode = new() { viewport = id, mode = Conversions.Unset(mode) } },
                })).Map(unit)
                : description.Match(
                    Some: value => IO.lift(() => {
                        _ = staged.SetDisplayModeOverride(value, id);
                        return Fault.Unless(Holds(staged), RhinoReason.Declined, (mode, id));
                    }),
                    None: () => id == Guid.Empty
                        ? IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, nameof(DisplayMode)))
                        : IO.lift(() => staged.RemoveDisplayModeOverride(id))))
            .Bracket().OnMainThread) with { Holds = Holds };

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
        })) with { Holds = Holds };
    }
}
