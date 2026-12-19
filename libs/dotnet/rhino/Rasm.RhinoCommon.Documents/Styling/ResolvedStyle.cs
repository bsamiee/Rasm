using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Styling;

// --- [MODELS] --------------------------------------------------------------------------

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
        => Scopes.Acquired(IO.lift(() => {
            using ObjectAttributes? duplicate = obj.Attributes.Duplicate();
            return Conversions.Required(duplicate, subject: obj.Id).Bind(effective => {
                if (Native.Available)
                    return Native.Value<byte>(obj.Id, _ => DocumentNative.rhino_attributes_apply_parental_control(
                        (void*)Attributes.NonConstPointer(effective), (void*)Attributes.ConstPointer(parentAttributes), (void*)Attributes.ConstPointer(parentLayer), controlLimits),
                        effective, parentAttributes, parentLayer).Bind(_ => Snapshot(doc, obj, effective, viewport, clipper));

                if (effective.ColorSource is ObjectColorSource.ColorFromParent) {
                    effective.ColorSource = parentAttributes.ColorSource is ObjectColorSource.ColorFromLayer ? ObjectColorSource.ColorFromObject : parentAttributes.ColorSource;
                    effective.ObjectColor = parentAttributes.ColorSource is ObjectColorSource.ColorFromLayer ? parentLayer.Color : parentAttributes.ObjectColor;
                }

                if (effective.PlotColorSource is ObjectPlotColorSource.PlotColorFromParent) {
                    effective.PlotColorSource = parentAttributes.PlotColorSource is ObjectPlotColorSource.PlotColorFromLayer
                        ? ObjectPlotColorSource.PlotColorFromObject
                        : parentAttributes.PlotColorSource;
                    effective.PlotColor = parentAttributes.PlotColorSource is ObjectPlotColorSource.PlotColorFromLayer
                        ? parentLayer.PlotColor
                        : parentAttributes.PlotColor;
                }

                if (effective.PlotWeightSource is ObjectPlotWeightSource.PlotWeightFromParent) {
                    effective.PlotWeightSource = parentAttributes.PlotWeightSource is ObjectPlotWeightSource.PlotWeightFromLayer
                        ? ObjectPlotWeightSource.PlotWeightFromObject
                        : parentAttributes.PlotWeightSource;
                    effective.PlotWeight = parentAttributes.PlotWeightSource is ObjectPlotWeightSource.PlotWeightFromLayer
                        ? parentLayer.PlotWeight
                        : parentAttributes.PlotWeight;
                }

                if (effective.LinetypeSource is ObjectLinetypeSource.LinetypeFromParent) {
                    effective.LinetypeSource = parentAttributes.LinetypeSource is ObjectLinetypeSource.LinetypeFromLayer ? ObjectLinetypeSource.LinetypeFromObject : parentAttributes.LinetypeSource;
                    effective.LinetypeIndex = parentAttributes.LinetypeSource is ObjectLinetypeSource.LinetypeFromLayer ? parentLayer.LinetypeIndex : parentAttributes.LinetypeIndex;
                }

                if (effective.MaterialSource is ObjectMaterialSource.MaterialFromParent) {
                    effective.MaterialSource = parentAttributes.MaterialSource is ObjectMaterialSource.MaterialFromLayer ? ObjectMaterialSource.MaterialFromObject : parentAttributes.MaterialSource;
                    effective.MaterialIndex = parentAttributes.MaterialSource is ObjectMaterialSource.MaterialFromLayer ? parentLayer.RenderMaterialIndex : parentAttributes.MaterialIndex;
                }

                if (effective.SectionAttributesSource is ObjectSectionAttributesSource.FromParent) {
                    effective.SectionAttributesSource = parentAttributes.SectionAttributesSource is ObjectSectionAttributesSource.FromLayer
                        ? ObjectSectionAttributesSource.FromObject
                        : parentAttributes.SectionAttributesSource;
                    effective.SectionStyleIndex = parentAttributes.SectionAttributesSource is ObjectSectionAttributesSource.FromLayer
                        ? parentLayer.SectionStyleIndex
                        : parentAttributes.SectionStyleIndex;
                }

                return Snapshot(doc, obj, effective, viewport, clipper);
            });
        }), static style => IO.lift(() => style.SectionStyle.Iter(static section => section.Dispose()))).OnMainThread;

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
