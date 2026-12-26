using System.Drawing;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record DisplayColor {
    public sealed record ByLayer : DisplayColor;

    public sealed record ByParent : DisplayColor;

    public sealed record ByMaterial : DisplayColor;

    public sealed record Own(Color Color) : DisplayColor;

    public static DisplayColor Of(ObjectAttributes attributes)
        => attributes.ColorSource switch {
            ObjectColorSource.ColorFromLayer => new ByLayer(),
            ObjectColorSource.ColorFromParent => new ByParent(),
            ObjectColorSource.ColorFromMaterial => new ByMaterial(),
            ObjectColorSource.ColorFromObject => new Own(attributes.ObjectColor),
        };

    public bool Matches(ObjectAttributes row)
        => this switch {
            ByLayer => row.ColorSource is ObjectColorSource.ColorFromLayer,
            ByParent => row.ColorSource is ObjectColorSource.ColorFromParent,
            ByMaterial => row.ColorSource is ObjectColorSource.ColorFromMaterial,
            Own own => row.ColorSource is ObjectColorSource.ColorFromObject && Conversions.Same(row.ObjectColor, own.Color),
        };

    internal void Apply(ObjectAttributes staged)
        => (staged.ColorSource, staged.ObjectColor) = this switch {
            ByLayer => (ObjectColorSource.ColorFromLayer, staged.ObjectColor),
            ByParent => (ObjectColorSource.ColorFromParent, staged.ObjectColor),
            ByMaterial => (ObjectColorSource.ColorFromMaterial, staged.ObjectColor),
            Own own => (ObjectColorSource.ColorFromObject, own.Color),
        };
}

public closed record PlotColor {
    public sealed record ByLayer : PlotColor;

    public sealed record ByParent : PlotColor;

    public sealed record ByDisplay : PlotColor;

    public sealed record Own(Color Color) : PlotColor;

    public static PlotColor Of(ObjectAttributes attributes)
        => attributes.PlotColorSource switch {
            ObjectPlotColorSource.PlotColorFromLayer => new ByLayer(),
            ObjectPlotColorSource.PlotColorFromParent => new ByParent(),
            ObjectPlotColorSource.PlotColorFromDisplay => new ByDisplay(),
            ObjectPlotColorSource.PlotColorFromObject => new Own(attributes.PlotColor),
        };

    public bool Matches(ObjectAttributes row)
        => this switch {
            ByLayer => row.PlotColorSource is ObjectPlotColorSource.PlotColorFromLayer,
            ByParent => row.PlotColorSource is ObjectPlotColorSource.PlotColorFromParent,
            ByDisplay => row.PlotColorSource is ObjectPlotColorSource.PlotColorFromDisplay,
            Own own => row.PlotColorSource is ObjectPlotColorSource.PlotColorFromObject && Conversions.Same(row.PlotColor, own.Color),
        };

    internal void Apply(ObjectAttributes staged)
        => (staged.PlotColorSource, staged.PlotColor) = this switch {
            ByLayer => (ObjectPlotColorSource.PlotColorFromLayer, staged.PlotColor),
            ByParent => (ObjectPlotColorSource.PlotColorFromParent, staged.PlotColor),
            ByDisplay => (ObjectPlotColorSource.PlotColorFromDisplay, staged.PlotColor),
            Own own => (ObjectPlotColorSource.PlotColorFromObject, own.Color),
        };
}

public closed record PlotWeightChannel {
    public sealed record ByLayer : PlotWeightChannel;

    public sealed record ByParent : PlotWeightChannel;

    public sealed record Own(PlotWeight Weight) : PlotWeightChannel;

    public static PlotWeightChannel Of(ObjectAttributes attributes)
        => attributes.PlotWeightSource switch {
            ObjectPlotWeightSource.PlotWeightFromLayer => new ByLayer(),
            ObjectPlotWeightSource.PlotWeightFromParent => new ByParent(),
            ObjectPlotWeightSource.PlotWeightFromObject => new Own(PlotWeight.FromHost(attributes.PlotWeight)),
        };

    internal void Apply(ObjectAttributes staged)
        => (staged.PlotWeightSource, staged.PlotWeight) = this switch {
            ByLayer => (ObjectPlotWeightSource.PlotWeightFromLayer, staged.PlotWeight),
            ByParent => (ObjectPlotWeightSource.PlotWeightFromParent, staged.PlotWeight),
            Own own => (ObjectPlotWeightSource.PlotWeightFromObject, own.Weight.ToHost()),
        };
}

public closed record LinetypeChannel {
    public sealed record ByLayer : LinetypeChannel;

    public sealed record ByParent : LinetypeChannel;

    public sealed record Table(LinetypeRef Reference) : LinetypeChannel;

    public sealed record Custom(Linetype Pattern) : LinetypeChannel;

    public Option<double> PatternScale { get; init; }

    public static IO<LinetypeChannel> Read(ObjectAttributes attributes)
        => Scopes.Acquired(IO.lift(() => Optional(attributes.GetCustomLinetype()))).Map(custom => {
            Option<double> scale = Conversions.Present(attributes.LinetypePatternScale).Filter(static value => value > 0d);
            LinetypeChannel channel = custom.Match(
                Some: static pattern => (LinetypeChannel)new Custom(pattern),
                None: () => attributes.LinetypeSource switch {
                    ObjectLinetypeSource.LinetypeFromLayer => new ByLayer(),
                    ObjectLinetypeSource.LinetypeFromParent => new ByParent(),
                    ObjectLinetypeSource.LinetypeFromObject => new Table(LinetypeRef.FromHost(attributes.LinetypeIndex).IfNone(static () => new LinetypeRef.Continuous())),
                });
            return channel with { PatternScale = scale };
        });

    internal IO<Unit> Apply(RhinoDoc doc, ObjectAttributes staged)
        => from validScale in IO.lift(() => PatternScale.Traverse(static scale => Fault.Unless(scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, scale)).As())
           from applied in this switch {
               ByLayer => IO.lift(() => {
                   staged.RemoveCustomLinetype();
                   staged.LinetypeSource = ObjectLinetypeSource.LinetypeFromLayer;
                   staged.LinetypeIndex = -1;
               }),
               ByParent => IO.lift(() => {
                   staged.RemoveCustomLinetype();
                   staged.LinetypeSource = ObjectLinetypeSource.LinetypeFromParent;
                   staged.LinetypeIndex = -1;
               }),
               Table { Reference: LinetypeRef.Custom custom } => IO.lift(() => {
                   staged.LinetypeSource = ObjectLinetypeSource.LinetypeFromObject;
                   staged.SetCustomLinetype(custom.Pattern);
               }),
               Table table => table.Reference.Resolve(doc).Bind(index => IO.lift(() => {
                   staged.RemoveCustomLinetype();
                   staged.LinetypeSource = ObjectLinetypeSource.LinetypeFromObject;
                   staged.LinetypeIndex = index;
               })),
               Custom custom => IO.lift(() => {
                   staged.LinetypeSource = ObjectLinetypeSource.LinetypeFromObject;
                   staged.SetCustomLinetype(custom.Pattern);
               }),
           }
           from scaled in IO.lift(() => PatternScale.Iter(scale => staged.LinetypePatternScale = scale))
           select scaled;
}

public closed record SectionStyleChannel {
    public sealed record ByLayer : SectionStyleChannel;

    public sealed record ByParent : SectionStyleChannel;

    public sealed record FromSectioner : SectionStyleChannel;

    public sealed record Table(ComponentRef<SectionStyle> Reference) : SectionStyleChannel;

    public sealed record Custom(SectionStyle Style) : SectionStyleChannel;

    public sealed record None : SectionStyleChannel;

    public static IO<SectionStyleChannel> Read(ObjectAttributes attributes)
        => Scopes.Acquired(IO.lift(() => Optional(attributes.GetCustomSectionStyle()))).Map(custom =>
            custom.Match(
                Some: static style => new Custom(style),
                None: () => attributes.SectionAttributesSource switch {
                    ObjectSectionAttributesSource.FromLayer => new ByLayer(),
                    ObjectSectionAttributesSource.FromParent => new ByParent(),
                    ObjectSectionAttributesSource.FromSectioner => new FromSectioner(),
                    ObjectSectionAttributesSource.FromObject => Conversions.Present(attributes.SectionStyleIndex)
                        .Match<SectionStyleChannel>(Some: static index => new Table(new ComponentRef<SectionStyle>.ByIndex(index)), None: static () => new None()),
                }));

    internal IO<Unit> Apply(RhinoDoc doc, ObjectAttributes staged)
        => this switch {
            ByLayer => IO.lift(() => {
                staged.RemoveCustomSectionStyle();
                staged.SectionAttributesSource = ObjectSectionAttributesSource.FromLayer;
                staged.SectionStyleIndex = RhinoMath.UnsetIntIndex;
            }),
            ByParent => IO.lift(() => {
                staged.RemoveCustomSectionStyle();
                staged.SectionAttributesSource = ObjectSectionAttributesSource.FromParent;
                staged.SectionStyleIndex = RhinoMath.UnsetIntIndex;
            }),
            FromSectioner => IO.lift(() => {
                staged.RemoveCustomSectionStyle();
                staged.SectionAttributesSource = ObjectSectionAttributesSource.FromSectioner;
                staged.SectionStyleIndex = RhinoMath.UnsetIntIndex;
            }),
            None => IO.lift(() => {
                staged.RemoveCustomSectionStyle();
                staged.SectionAttributesSource = ObjectSectionAttributesSource.FromObject;
                staged.SectionStyleIndex = RhinoMath.UnsetIntIndex;
            }),
            Table table => SectionStyles.Table.Find(doc, table.Reference).Bind(row => IO.lift(() => {
                staged.RemoveCustomSectionStyle();
                staged.SectionAttributesSource = ObjectSectionAttributesSource.FromObject;
                staged.SectionStyleIndex = row.Index;
            })),
            Custom custom => IO.lift(() => {
                staged.SectionAttributesSource = ObjectSectionAttributesSource.FromObject;
                staged.SectionStyleIndex = RhinoMath.UnsetIntIndex;
                staged.SetCustomSectionStyle(custom.Style);
            }),
        };
}

public closed record MaterialLink {
    public sealed record ByLayer : MaterialLink;

    public sealed record ByParent : MaterialLink;

    public sealed record TableIndex(int Index) : MaterialLink;

    public sealed record RenderMaterial(Guid Id) : MaterialLink;

    public static IO<MaterialLink> Read(RhinoObject owner)
        => IO.lift(() => owner.Attributes.MaterialSource switch {
            ObjectMaterialSource.MaterialFromLayer => new ByLayer(),
            ObjectMaterialSource.MaterialFromParent => new ByParent(),
            ObjectMaterialSource.MaterialFromObject => Optional(owner.RenderMaterial)
                .Map<MaterialLink>(static material => new RenderMaterial(material.Id))
                .IfNone(() => new TableIndex(owner.Attributes.MaterialIndex)),
        }).OnMainThread;

    public static Seq<ComponentIndex> Subobjects(RhinoObject owner) => Conversions.Rows(owner.SubobjectMaterialComponents);

    public static IO<HashMap<ComponentIndex, Guid>> Assignments(RhinoObject owner, ComponentIndex part)
        => IO.lift(() => toHashMap((part.IsSet switch {
            true => Seq(part),
            false => part.Cons(Subobjects(owner)),
        }).Choose(component => Optional(owner.GetRenderMaterial(component)).Map(material => (component, material.Id))))).OnMainThread;

    internal IO<Unit> Apply(RhinoDoc doc, ObjectAttributes staged) {
        return IO.lift(() => this switch {
            ByLayer => Set(ObjectMaterialSource.MaterialFromLayer),
            ByParent => Set(ObjectMaterialSource.MaterialFromParent),
            TableIndex table => Fault.Unless(table.Index >= -1, RhinoReason.OutOfRange, table.Index).Map(_ => Set(ObjectMaterialSource.MaterialFromObject, table.Index)),
            RenderMaterial render => Conversions.Required(doc.RenderMaterials.Find(render.Id), subject: render.Id).Bind(material =>
                toSeq(doc.Materials).Find(row => !row.IsDeleted && row.RenderMaterialInstanceId == render.Id).Match<Fin<Unit>>(
                    Some: row => Set(ObjectMaterialSource.MaterialFromObject, row.Index),
                    None: () => {
                        staged.MaterialIndex = -1;
                        staged.RenderMaterial = material;
                        return Fault.Unless(staged.MaterialIndex >= 0, RhinoReason.Declined, render.Id);
                    })),
        });

        Unit Set(ObjectMaterialSource source, int index = -1) {
            staged.MaterialSource = source;
            staged.MaterialIndex = index;
            return unit;
        }
    }
}

public closed record HatchBoundaryColor {
    public sealed record ByLayer : HatchBoundaryColor;

    public sealed record ByObject : HatchBoundaryColor;

    public sealed record ByParent : HatchBoundaryColor;

    public sealed record Custom(Color Color) : HatchBoundaryColor;

    public static HatchBoundaryColor Of(ItemColorSource source, Color custom)
        => source switch {
            ItemColorSource.ColorFromLayer => new ByLayer(),
            ItemColorSource.ColorFromObject => new ByObject(),
            ItemColorSource.ColorFromParent => new ByParent(),
            ItemColorSource.ColorCustom => new Custom(custom),
        };

    public bool Matches(ItemColorSource source, Color custom)
        => this switch {
            ByLayer => source is ItemColorSource.ColorFromLayer,
            ByObject => source is ItemColorSource.ColorFromObject,
            ByParent => source is ItemColorSource.ColorFromParent,
            Custom color => source is ItemColorSource.ColorCustom && Conversions.Same(custom, color.Color),
        };

    internal (ItemColorSource Source, Color Color) ToHost()
        => this switch {
            ByLayer => (ItemColorSource.ColorFromLayer, Color.Empty),
            ByObject => (ItemColorSource.ColorFromObject, Color.Empty),
            ByParent => (ItemColorSource.ColorFromParent, Color.Empty),
            Custom custom => (ItemColorSource.ColorCustom, custom.Color),
        };
}

public sealed record HatchAppearance(
    Option<Color> BackgroundDisplay = default,
    Option<Color> BackgroundPrint = default,
    bool BoundaryVisible = false,
    Option<HatchBoundaryColor> BoundaryColor = default,
    Option<HatchBoundaryColor> BoundaryPlotColor = default,
    Option<SectionPlotWeight> BoundaryWeight = default) {
    public static HatchAppearance Of(ObjectAttributes attributes)
        => new(
            Conversions.Present(attributes.HatchBackgroundFillColor),
            Conversions.Present(attributes.HatchBackgroundFillPrintColor),
            attributes.HatchBoundaryVisible,
            Some(HatchBoundaryColor.Of(attributes.HatchBoundaryColorSource, attributes.HatchBoundaryColor)),
            Some(HatchBoundaryColor.Of(attributes.HatchBoundaryPlotColorSource, attributes.HatchBoundaryPlotColor)),
            Some(SectionPlotWeight.FromHost(attributes.HatchBoundaryPlotWeightMillimeters)));

    public bool Matches(ObjectAttributes row)
        => BackgroundDisplay.Match(Some: color => !row.HatchBackgroundFillColor.IsEmpty && Conversions.Same(row.HatchBackgroundFillColor, color),
                None: () => row.HatchBackgroundFillColor.IsEmpty)
            && BackgroundPrint.Match(Some: color => !row.HatchBackgroundFillPrintColor.IsEmpty && Conversions.Same(row.HatchBackgroundFillPrintColor, color),
                None: () => row.HatchBackgroundFillPrintColor.IsEmpty)
            && row.HatchBoundaryVisible == BoundaryVisible
            && BoundaryColor.ForAll(color => color.Matches(row.HatchBoundaryColorSource, row.HatchBoundaryColor))
            && BoundaryPlotColor.ForAll(color => color.Matches(row.HatchBoundaryPlotColorSource, row.HatchBoundaryPlotColor))
            && BoundaryWeight.IfNone(static () => new SectionPlotWeight.FromObject()).Matches(row.HatchBoundaryPlotWeightMillimeters);

    internal Fin<Unit> Apply(ObjectAttributes staged)
        => BoundaryWeight.IfNone(static () => new SectionPlotWeight.FromObject()).ToHost().Map(weight => {
            staged.HatchBackgroundFillColor = Conversions.Unset(BackgroundDisplay);
            staged.HatchBackgroundFillPrintColor = Conversions.Unset(BackgroundPrint);
            staged.HatchBoundaryVisible = BoundaryVisible;
            BoundaryColor.Iter(color => (staged.HatchBoundaryColorSource, staged.HatchBoundaryColor) = color.ToHost());
            BoundaryPlotColor.Iter(color => (staged.HatchBoundaryPlotColorSource, staged.HatchBoundaryPlotColor) = color.ToHost());
            staged.HatchBoundaryPlotWeightMillimeters = weight;
            return unit;
        });
}

public sealed record LayerViewportOverride(
    Option<Color> Color = default,
    Option<Color> PlotColor = default,
    Option<PlotWeight> PlotWeight = default,
    Option<bool> Visible = default,
    Option<bool> PersistentVisibility = default,
    Option<bool> VisibleInNewDetails = default) {
    public static LayerViewportOverride Of(Layer layer, Guid viewport)
        => layer.HasPerViewportSettings(viewport)
            ? new(
                Conversions.Present(layer.PerViewportColor(viewport)),
                Conversions.Present(layer.PerViewportPlotColor(viewport)),
                Some(Tables.PlotWeight.FromHost(layer.PerViewportPlotWeight(viewport))),
                Some(layer.PerViewportIsVisible(viewport)),
                Some(layer.PerViewportPersistentVisibility(viewport)),
                Some(layer.PerViewportIsVisibleInNewDetails))
            : new(VisibleInNewDetails: Some(layer.PerViewportIsVisibleInNewDetails));

    internal void Apply(Layer staged, Guid viewport) {
        Color.Iter(color => staged.SetPerViewportColor(viewport, color));
        PlotColor.Iter(color => staged.SetPerViewportPlotColor(viewport, color));
        PlotWeight.Iter(weight => staged.SetPerViewportPlotWeight(viewport, weight.ToHost()));
        Visible.Iter(visible => staged.SetPerViewportVisible(viewport, visible));
        PersistentVisibility.Iter(visible => staged.SetPerViewportPersistentVisibility(viewport, visible));
        VisibleInNewDetails.Iter(visible => staged.PerViewportIsVisibleInNewDetails = visible);
    }
}
