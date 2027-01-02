using System.Collections.Generic;
using System.Drawing;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Views;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ResolvedStyle(Color DrawColor, Color PlotColor, PlotWeight PlotWeight, Linetype Linetype, Material Material, SectionStyle Section) {
    public double LinetypeScale { get; init; }
    public Option<SectionStyle> Hatch { get; init; }
    public bool Visible { get; init; }

    public static IO<ResolvedStyle> Of(RhinoDoc doc, PlacedObject piece, Option<Guid> viewport = default, Option<ClippingPlaneObject> clipper = default)
        => Scopes.Captured(
            Inherited(doc, piece.Object, piece.Within, viewport).Bind(held => IO.lift(() => Resolved(doc, piece, viewport, clipper, held.Own, held.Around))).Bracket(),
            static style => [style.Linetype, style.Section, .. style.Hatch.ToSeq()]).OnMainThread;

    internal static IO<(ObjectAttributes Own, Option<ObjectAttributes> Around)> Inherited(RhinoDoc doc, RhinoObject item, Seq<InstanceObject> within, Option<Guid> viewport)
        => from own in Scopes.Acquired(Calls.Of(item.Attributes.Duplicate))
           from around in within.Last.Traverse(outer => Inherited(doc, outer, within.Init, viewport)
               .Bind(held => Inherit(doc, own, held.Own, outer.Attributes, viewport).Map(_ => held.Own))).As()
           select (own, around);

    internal static IO<Unit> Inherit(RhinoDoc doc, ObjectAttributes own, ObjectAttributes parent, ObjectAttributes lined, Option<Guid> viewport)
        => (from layer in IO.lift(() => doc.Layers[parent.LayerIndex])
            from line in when(own.LinetypeSource is ObjectLinetypeSource.LinetypeFromParent, Scopes.Acquired(IO.lift(() =>
                    parent.LinetypeSource is ObjectLinetypeSource.LinetypeFromObject ? Optional(lined.GetCustomLinetype()) : None))
                .Bind(custom => IO.lift(() => own.SetCustomLinetype(custom.ValueUnsafe())))).As()
            from section in when(own.SectionAttributesSource is ObjectSectionAttributesSource.FromParent, Scopes.Acquired(IO.lift(() =>
                    Optional(parent.SectionAttributesSource is ObjectSectionAttributesSource.FromLayer ? layer.GetCustomSectionStyle() : parent.GetCustomSectionStyle())))
                .Bind(custom => IO.lift(() => own.SetCustomSectionStyle(custom.ValueUnsafe())))).As()
            let view = Conversions.Unset(viewport)
            from taken in IO.lift(() => {
                (own.Visible, own.DisplayOrder) = (own.Visible && parent.Visible, parent.DisplayOrder);
                (own.ColorSource, own.ObjectColor) = Followed((own.ColorSource, own.ObjectColor), (parent.ColorSource, parent.ObjectColor),
                    ObjectColorSource.ColorFromParent, ObjectColorSource.ColorFromLayer, (ObjectColorSource.ColorFromObject, layer.PerViewportColor(view)));
                (own.PlotColorSource, own.PlotColor) = Followed((own.PlotColorSource, own.PlotColor), (parent.PlotColorSource, parent.PlotColor),
                    ObjectPlotColorSource.PlotColorFromParent, ObjectPlotColorSource.PlotColorFromLayer, (ObjectPlotColorSource.PlotColorFromObject, layer.PerViewportPlotColor(view)));
                (own.HatchBoundaryColorSource, own.HatchBoundaryColor) = Boundary(own.HatchBoundaryColorSource, own.HatchBoundaryColor, () => parent.DrawColor(doc, view));
                (own.HatchBoundaryPlotColorSource, own.HatchBoundaryPlotColor) = Boundary(own.HatchBoundaryPlotColorSource, own.HatchBoundaryPlotColor, () => parent.ComputedPlotColor(doc, view));
                (own.PlotWeightSource, own.PlotWeight) = Followed((own.PlotWeightSource, own.PlotWeight), (parent.PlotWeightSource, parent.PlotWeight),
                    ObjectPlotWeightSource.PlotWeightFromParent, ObjectPlotWeightSource.PlotWeightFromLayer, (ObjectPlotWeightSource.PlotWeightFromObject, layer.PerViewportPlotWeight(view)));
                (own.LinetypeSource, own.LinetypeIndex) = Followed((own.LinetypeSource, own.LinetypeIndex), (parent.LinetypeSource, parent.LinetypeIndex),
                    ObjectLinetypeSource.LinetypeFromParent, ObjectLinetypeSource.LinetypeFromLayer, (ObjectLinetypeSource.LinetypeFromObject, layer.LinetypeIndex));
                (own.MaterialSource, own.MaterialIndex) = Followed((own.MaterialSource, own.MaterialIndex), (parent.MaterialSource, parent.MaterialIndex),
                    ObjectMaterialSource.MaterialFromParent, ObjectMaterialSource.MaterialFromLayer, (ObjectMaterialSource.MaterialFromObject, layer.RenderMaterialIndex));
                (own.SectionAttributesSource, own.SectionStyleIndex) = Followed((own.SectionAttributesSource, own.SectionStyleIndex), (parent.SectionAttributesSource, parent.SectionStyleIndex),
                    ObjectSectionAttributesSource.FromParent, ObjectSectionAttributesSource.FromLayer, (ObjectSectionAttributesSource.FromObject, layer.SectionStyleIndex));
            })
            select taken).Bracket();

    private static (ItemColorSource, Color) Boundary(ItemColorSource source, Color color, Func<Color> parent)
        => source is ItemColorSource.ColorFromParent ? (ItemColorSource.ColorCustom, parent()) : (source, color);

    private static (TSource Source, T Value) Followed<TSource, T>(
        (TSource Source, T Value) own, (TSource Source, T Value) parent, TSource byParent, TSource byLayer, (TSource Source, T Value) ofLayer) where TSource : struct, Enum
        => (EqualityComparer<TSource>.Default.Equals(own.Source, byParent), EqualityComparer<TSource>.Default.Equals(parent.Source, byLayer)) switch {
            (false, _) => own,
            (true, true) => ofLayer,
            (true, false) => parent,
        };

    private static Fin<ResolvedStyle> Resolved(
        RhinoDoc doc, PlacedObject piece, Option<Guid> viewport, Option<ClippingPlaneObject> clipper, ObjectAttributes own, Option<ObjectAttributes> around) {
        ObjectAttributes stated = piece.Object.Attributes;
        Layer layer = doc.Layers[stated.LayerIndex];
        Guid view = Conversions.Unset(viewport);
        Linetype linetype = Lined(doc, Worn(own.LinetypeSource is ObjectLinetypeSource.LinetypeFromParent));
        PlotWeight weight = PlotWeight.FromHost(Worn(stated.PlotWeightSource is ObjectPlotWeightSource.PlotWeightFromParent).ComputedPlotWeight(doc, view));
        Color drawn = Worn(stated.ColorSource is ObjectColorSource.ColorFromParent).DrawColor(doc, view);
        (own.ColorSource, own.ObjectColor) = (ObjectColorSource.ColorFromObject, drawn);
        Color plotted = Worn(stated.PlotColorSource is ObjectPlotColorSource.PlotColorFromParent).ComputedPlotColor(doc, view);
        (own.PlotColorSource, own.PlotColor) = (ObjectPlotColorSource.PlotColorFromObject, plotted);
        return Sectioned().Map(section =>
            new ResolvedStyle(drawn, plotted, weight, linetype, piece.Object.GetMaterial(ComponentIndex.Unset, Utilities.DefaultRenderPlugInId, own), section) {
                LinetypeScale = stated.LinetypePatternScale,
                Hatch = piece.Object is HatchObject { HatchGeometry: { } hatch } ? Some(Filled(hatch)) : None,
                Visible = piece.Shows(viewport) && viewport.ForAll(id => Viewports.Read(doc, id, row => Some(piece.Owner.IsActiveInViewport(row.Viewport))).IfNone(noneValue: true)),
            });

        ObjectAttributes Worn(bool byParent) => byParent ? around.IfNone(own) : own;

        double Weighed(double millimeters) => PlotWeight.FromSection(millimeters).IfNone(weight).ToHost();

        Fin<SectionStyle> Sectioned() {
            Option<ObjectAttributes> sectioner = clipper.Filter(_ => own.SectionAttributesSource is ObjectSectionAttributesSource.FromSectioner).Map(static plane => plane.Attributes);
            ObjectAttributes cut = sectioner.IfNone(own);
            Fin<SectionStyle> style = own.SectionAttributesSource is ObjectSectionAttributesSource.FromParent
                ? new SectionStyle { BoundaryColor = drawn, BoundaryPrintColor = plotted, HatchPatternColor = drawn, HatchPatternPrintColor = plotted }
                : Conversions.Required(cut.ComputedSectionStyle(doc, cut, computeColors: true, view), subject: piece.Object.Id);
            return style.Map(section => {
                Seq<Linetype> edges = (Optional(section.GetBoundaryLinetype()) || Optional(doc.Linetypes.FindIndex(section.BoundaryLinetypeIndex))
                    || sectioner.Map(attributes => Lined(doc, attributes))).ToSeq();
                section.SetBoundaryLinetype(edges.Head.IfNone(linetype));
                Calls.Disposed(edges);
                (section.BoundaryPlotWeightMillimeters, section.HatchPatternPlotWeightMillimeters) =
                    (Weighed(section.BoundaryPlotWeightMillimeters), Weighed(section.HatchPatternPlotWeightMillimeters));
                (section.HatchIndex, section.BackgroundFillMode) = section.SectionFillRule is ObjectSectionFillRule.SolidObjects && !piece.Object.IsSolid
                    ? (RhinoMath.UnsetIntIndex, SectionBackgroundFillMode.None)
                    : (section.HatchIndex, section.BackgroundFillMode);
                return section;
            });
        }

        SectionStyle Filled(Hatch hatch) {
            SectionStyle filled = new() {
                HatchIndex = hatch.PatternIndex,
                HatchScale = hatch.PatternScale,
                HatchRotationRadians = hatch.PatternRotation,
                HatchPatternColor = drawn,
                HatchPatternPrintColor = plotted,
                HatchPatternPlotWeightMillimeters = weight.ToHost(),
                BackgroundFillMode = Conversions.Present(stated.HatchBackgroundFillColor).IsSome || Conversions.Present(stated.HatchBackgroundFillPrintColor).IsSome
                    ? SectionBackgroundFillMode.SolidColor
                    : SectionBackgroundFillMode.None,
                BackgroundFillColor = stated.HatchBackgroundFillColor,
                BackgroundFillPrintColor = stated.HatchBackgroundFillPrintColor,
                BoundaryVisible = stated.HatchBoundaryVisible,
                BoundaryWidthScale = 1d,
                BoundaryColor = Edged(own.HatchBoundaryColorSource, own.HatchBoundaryColor, drawn, layer.PerViewportColor(view)),
                BoundaryPrintColor = Edged(own.HatchBoundaryPlotColorSource, own.HatchBoundaryPlotColor, plotted, layer.PerViewportPlotColor(view)),
                BoundaryPlotWeightMillimeters = Weighed(stated.HatchBoundaryPlotWeightMillimeters),
            };
            filled.SetBoundaryLinetype(linetype);
            return filled;
        }

        static Color Edged(ItemColorSource source, Color custom, Color ofObject, Color ofLayer)
            => source switch {
                ItemColorSource.ColorFromLayer or ItemColorSource.ColorFromParent => ofLayer,
                ItemColorSource.ColorFromObject => ofObject,
                ItemColorSource.ColorCustom => Conversions.Present(custom).IfNone(ofObject),
            };
    }

    private static Linetype Lined(RhinoDoc doc, ObjectAttributes attributes)
        => (attributes.LinetypeSource switch {
            ObjectLinetypeSource.LinetypeFromObject => Optional(attributes.GetCustomLinetype()) || Optional(doc.Linetypes.FindIndex(attributes.LinetypeIndex)),
            ObjectLinetypeSource.LinetypeFromLayer or ObjectLinetypeSource.LinetypeFromParent => Optional(doc.Linetypes.FindIndex(doc.Layers[attributes.LayerIndex].LinetypeIndex)),
        }).IfNone(static () => Linetype.Continuous);
}
