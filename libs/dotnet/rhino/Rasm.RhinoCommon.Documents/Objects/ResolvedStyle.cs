using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ResolvedStyle(
    Color DrawColor,
    Color PlotColor,
    double PlotWeightMillimeters,
    Option<SectionStyle> SectionStyle,
    bool Visible,
    int LinetypeIndex,
    Option<Guid> RenderMaterialId);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class ResolvedStyles {
    public static IO<ResolvedStyle> Of(RhinoDoc doc, RhinoObject obj, Option<Guid> viewport = default, Option<ClippingPlaneObject> clipper = default)
        => Scopes.Acquired(
            IO.lift(() => Snapshot(doc, obj, obj.Attributes, viewport, clipper)),
            static style => IO.lift(() => style.SectionStyle.Iter(static section => section.Dispose()))).OnMainThread;

    public static IO<ResolvedStyle> Of(
        RhinoDoc doc, RhinoObject obj, ObjectAttributes parentAttributes, Layer parentLayer, Option<Guid> viewport = default, Option<ClippingPlaneObject> clipper = default,
        uint controlLimits = uint.MaxValue)
        => Scopes.Acquired(
            use(Calls.Of(obj.Attributes.Duplicate)).Bind(effective => Inherit(effective, parentAttributes, parentLayer, viewport, controlLimits)
                >> IO.lift(() => Snapshot(doc, obj, effective, viewport, clipper))).Bracket(),
            static style => IO.lift(() => style.SectionStyle.Iter(static section => section.Dispose()))).OnMainThread;

    // --- [INHERITANCE]

    internal static IO<Unit> Inherit(ObjectAttributes held, ObjectAttributes parent, Layer layer, Option<Guid> viewport = default, uint controlLimits = uint.MaxValue)
        => (from parentSection in Scopes.Acquired(IO.lift(() => Optional(parent.GetCustomSectionStyle())))
            from layerSection in Scopes.Acquired(IO.lift(() => Optional(layer.GetCustomSectionStyle())))
            from inherited in IO.lift(() => Inherited(held, parent, layer, Conversions.Unset(viewport), controlLimits, parentSection, layerSection))
            select inherited).Bracket();

    private static Unit Inherited(ObjectAttributes held, ObjectAttributes parent, Layer layer, Guid viewport, uint limits, Option<SectionStyle> parentSection, Option<SectionStyle> layerSection) {
        bool Follows(uint bit, bool byParent) => byParent && (limits & bit) is not 0u;

        held.Visible = held.Visible && (parent.Visible || !Follows(0x01u, byParent: true));
        held.DisplayOrder = Follows(0x40u, byParent: true) ? parent.DisplayOrder : held.DisplayOrder;
        (held.ColorSource, held.ObjectColor) = (Follows(0x02u, held.ColorSource is ObjectColorSource.ColorFromParent), parent.ColorSource) switch {
            (false, _) => (held.ColorSource, held.ObjectColor),
            (true, ObjectColorSource.ColorFromLayer) => (ObjectColorSource.ColorFromObject, layer.PerViewportColor(viewport)),
            (true, var source) => (source, parent.ObjectColor),
        };
        (held.MaterialSource, held.MaterialIndex) = (Follows(0x04u, held.MaterialSource is ObjectMaterialSource.MaterialFromParent), parent.MaterialSource) switch {
            (false, _) => (held.MaterialSource, held.MaterialIndex),
            (true, ObjectMaterialSource.MaterialFromLayer) => (ObjectMaterialSource.MaterialFromObject, layer.RenderMaterialIndex),
            (true, var source) => (source, parent.MaterialIndex),
        };
        (held.PlotColorSource, held.PlotColor) = (Follows(0x08u, held.PlotColorSource is ObjectPlotColorSource.PlotColorFromParent), parent.PlotColorSource) switch {
            (false, _) => (held.PlotColorSource, held.PlotColor),
            (true, ObjectPlotColorSource.PlotColorFromLayer) => (ObjectPlotColorSource.PlotColorFromObject, layer.PerViewportPlotColor(viewport)),
            (true, var source) => (source, parent.PlotColor),
        };
        (held.PlotWeightSource, held.PlotWeight) = (Follows(0x10u, held.PlotWeightSource is ObjectPlotWeightSource.PlotWeightFromParent), parent.PlotWeightSource) switch {
            (false, _) => (held.PlotWeightSource, held.PlotWeight),
            (true, ObjectPlotWeightSource.PlotWeightFromLayer) => (ObjectPlotWeightSource.PlotWeightFromObject, layer.PerViewportPlotWeight(viewport)),
            (true, var source) => (source, parent.PlotWeight),
        };
        (held.LinetypeSource, held.LinetypeIndex) = (Follows(0x20u, held.LinetypeSource is ObjectLinetypeSource.LinetypeFromParent), parent.LinetypeSource) switch {
            (false, _) => (held.LinetypeSource, held.LinetypeIndex),
            (true, ObjectLinetypeSource.LinetypeFromLayer) => (ObjectLinetypeSource.LinetypeFromObject, layer.LinetypeIndex),
            (true, var source) => (source, parent.LinetypeIndex),
        };
        Option<SectionStyle> custom;
        (custom, held.SectionAttributesSource, held.SectionStyleIndex)
            = (Follows(0x100u, held.SectionAttributesSource is ObjectSectionAttributesSource.FromParent), parent.SectionAttributesSource) switch {
                (false, _) => (None, held.SectionAttributesSource, held.SectionStyleIndex),
                (true, ObjectSectionAttributesSource.FromLayer) => (layerSection, ObjectSectionAttributesSource.FromObject, layer.SectionStyleIndex),
                (true, var source) => (parentSection, source, parent.SectionStyleIndex),
            };
        return custom.Iter(style => held.SetCustomSectionStyle(style));
    }

    public static Color DrawColor(File3dm archive, ObjectAttributes attributes, Option<Guid> viewport = default)
        => viewport.Match(Some: id => attributes.DrawColor(archive, id), None: () => attributes.DrawColor(archive));

    private static Fin<ResolvedStyle> Snapshot(
        RhinoDoc doc, RhinoObject obj, ObjectAttributes effective, Option<Guid> viewport, Option<ClippingPlaneObject> clipper) {
        Fin<bool> visible = Native.Available
            ? Native.Value<bool>(obj.Id, shown => DocumentNative.rhino_object_per_viewport_visible(
                doc.RuntimeSerialNumber, obj.RuntimeSerialNumber, Conversions.Unset(viewport), shown))
            : !obj.IsHidden && Optional(doc.Layers.FindIndex(effective.LayerIndex)).Exists(layer =>
                viewport.Match(Some: id => layer.PerViewportIsVisible(id) && !effective.HasHideInDetailOverrideSet(id), None: () => layer.IsVisible));
        return visible.Map(shown => new ResolvedStyle(
            viewport.Match(Some: id => effective.DrawColor(doc, id), None: () => effective.DrawColor(doc)),
            viewport.Match(Some: id => effective.ComputedPlotColor(doc, id), None: () => effective.ComputedPlotColor(doc)),
            viewport.Match(Some: id => effective.ComputedPlotWeight(doc, id), None: () => effective.ComputedPlotWeight(doc)),
            Optional(effective.ComputedSectionStyle(
                doc, clipper.Map(static plane => plane.Attributes).ValueUnsafe(), computeColors: true, Conversions.Unset(viewport))),
            shown,
            effective.LinetypeSource switch {
                ObjectLinetypeSource.LinetypeFromObject => effective.LinetypeIndex,
                ObjectLinetypeSource.LinetypeFromLayer or ObjectLinetypeSource.LinetypeFromParent =>
                    Optional(doc.Layers.FindIndex(effective.LayerIndex)).Map(static layer => layer.LinetypeIndex).IfNone(effective.LinetypeIndex),
            },
            Optional(obj.GetRenderMaterial(ComponentIndex.Unset, Guid.Empty, effective)).Map(static material => material.Id)));
    }
}
