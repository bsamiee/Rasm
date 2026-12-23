using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Styles;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewportCurve {
    public Option<bool> Visible { get; init; }
    public Option<bool> UseObjectColor { get; init; }
    public Option<Color> Color { get; init; }
    public Option<int> Pixels { get; init; }
    public Option<DisplayPipelineAttributes.CurveThicknessUse> WidthSource { get; init; }
    public Option<float> ObjectScale { get; init; }

    public ViewportCurve() { }
    public ViewportCurve(ViewportStroke stroke) => (Visible, Color, Pixels) = (true, stroke.Color, stroke.Pixels);

    public static ViewportCurve Read(DisplayPipelineAttributes attributes) => new() {
        Visible = attributes.ShowCurves, UseObjectColor = !attributes.UseSingleCurveColor,
        Color = attributes.CurveColor, Pixels = attributes.CurveThickness, WidthSource = attributes.CurveThicknessUsage,
        ObjectScale = attributes.CurveThicknessScale,
    };

    internal void Apply(DisplayPipelineAttributes attributes) {
        (Visible || Color.Map(static _ => true) || Pixels.Map(static _ => true)).Iter(value => attributes.ShowCurves = value);
        (UseObjectColor.Map(static value => !value) || Color.Map(static _ => true)).Iter(value => attributes.UseSingleCurveColor = value);
        Color.Iter(value => attributes.CurveColor = value);
        (WidthSource || Pixels.Map(static _ => DisplayPipelineAttributes.CurveThicknessUse.Pixels)
            || ObjectScale.Map(static _ => DisplayPipelineAttributes.CurveThicknessUse.ObjectWidth)).Iter(attributes.SetCurveThicknessUsage);
        Pixels.Iter(value => attributes.CurveThickness = value);
        ObjectScale.Iter(value => attributes.CurveThicknessScale = value);
    }
}

public sealed record ViewportIsocurves {
    public Option<bool> Visible { get; init; }
    public Option<bool> Planar { get; init; }
    public Option<DisplayPipelineAttributes.SurfaceIsoColorUse> ColorSource { get; init; }
    public Option<Color> Color { get; init; }
    public Option<Color> ColorU { get; init; }
    public Option<Color> ColorV { get; init; }
    public Option<DisplayPipelineAttributes.SurfaceIsoThicknessUse> WidthSource { get; init; }
    public Option<int> Pixels { get; init; }
    public Option<int> PixelsU { get; init; }
    public Option<int> PixelsV { get; init; }
    public Option<float> ScaleU { get; init; }
    public Option<float> ScaleV { get; init; }
    public Option<float> ScaleW { get; init; }
    public Option<(bool U, bool V, bool W)> Pattern { get; init; }

    public static ViewportIsocurves Read(DisplayPipelineAttributes attributes) {
        attributes.GetSurfaceIsoApplyPattern(out bool u, out bool v, out bool w);
        return new ViewportIsocurves {
            Visible = attributes.ShowIsoCurves, Planar = attributes.SurfaceIsoShowForFlatFaces,
            ColorSource = attributes.GetSurfaceIsoColorUsage(), Color = attributes.SurfaceIsoUVColor,
            ColorU = attributes.SurfaceIsoUColor, ColorV = attributes.SurfaceIsoVColor,
            WidthSource = attributes.GetSurfaceIsoThicknessUsage(), Pixels = attributes.SurfaceIsoThickness,
            PixelsU = attributes.SurfaceIsoUThickness, PixelsV = attributes.SurfaceIsoVThickness, ScaleU = attributes.SurfaceIsoThicknessUScale,
            ScaleV = attributes.SurfaceIsoThicknessVScale, ScaleW = attributes.SurfaceIsoThicknessWScale, Pattern = (u, v, w),
        };
    }

    internal void Apply(DisplayPipelineAttributes attributes) {
        Visible.Iter(value => attributes.ShowIsoCurves = value);
        Planar.Iter(value => attributes.SurfaceIsoShowForFlatFaces = value);
        (ColorSource || ColorU.Map(static _ => DisplayPipelineAttributes.SurfaceIsoColorUse.SpecifiedUV)
            || ColorV.Map(static _ => DisplayPipelineAttributes.SurfaceIsoColorUse.SpecifiedUV)
            || Color.Map(static _ => DisplayPipelineAttributes.SurfaceIsoColorUse.SingleColorForAll))
            .Iter(attributes.SetSurfaceIsoColorUsage);
        Color.Iter(value => attributes.SurfaceIsoUVColor = value);
        ColorU.Iter(value => attributes.SurfaceIsoUColor = value);
        ColorV.Iter(value => attributes.SurfaceIsoVColor = value);
        (WidthSource || PixelsU.Map(static _ => DisplayPipelineAttributes.SurfaceIsoThicknessUse.PixelsUV)
            || PixelsV.Map(static _ => DisplayPipelineAttributes.SurfaceIsoThicknessUse.PixelsUV)
            || Pixels.Map(static _ => DisplayPipelineAttributes.SurfaceIsoThicknessUse.SingleWidthForAllCurves)
            || ScaleU.Map(static _ => DisplayPipelineAttributes.SurfaceIsoThicknessUse.ObjectWidth)
            || ScaleV.Map(static _ => DisplayPipelineAttributes.SurfaceIsoThicknessUse.ObjectWidth)
            || ScaleW.Map(static _ => DisplayPipelineAttributes.SurfaceIsoThicknessUse.ObjectWidth))
            .Iter(attributes.SetSurfaceIsoThicknessUsage);
        Pixels.Iter(value => attributes.SurfaceIsoThickness = value);
        PixelsU.Iter(value => attributes.SurfaceIsoUThickness = value);
        PixelsV.Iter(value => attributes.SurfaceIsoVThickness = value);
        ScaleU.Iter(value => attributes.SurfaceIsoThicknessUScale = value);
        ScaleV.Iter(value => attributes.SurfaceIsoThicknessVScale = value);
        ScaleW.Iter(value => attributes.SurfaceIsoThicknessWScale = value);
        Pattern.Iter(value => attributes.SetSurfaceIsoApplyPattern(value.U, value.V, value.W));
    }
}

public sealed partial record ViewportStyle {
    public static StyleSlot<ViewportCurve> Curves { get; } = new(new ModeSetting<ViewportCurve>(ViewportCurve.Read, static (attributes, value) => value.Apply(attributes)));
    public static StyleSlot<ViewportIsocurves> Isocurves { get; } = new(new ModeSetting<ViewportIsocurves>(ViewportIsocurves.Read, static (attributes, value) => value.Apply(attributes)));
}
