using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Styles;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ViewportLine {
    Surface,
    NakedSurface,
    Mesh,
    NakedMesh,
    NonmanifoldMesh,
    MeshWires,
    SmoothSubD,
    CreaseSubD,
    BoundarySubD,
    NonmanifoldSubD,
}

public enum ViewportLineWidth {
    Pixels,
    Object,
    Surface,
}

public sealed record ViewportStroke(Color Color, int Pixels);

public sealed record ViewportLineStyle {
    public Option<bool> Visible { get; init; }
    public Option<Color> Color { get; init; }
    public Option<float> Pixels { get; init; }
    public Option<ViewportLineWidth> WidthSource { get; init; }
    public Option<float> ObjectScale { get; init; }
    public Option<bool> ApplyPattern { get; init; }

    public ViewportLineStyle() { }
    public ViewportLineStyle(ViewportStroke stroke) => (Visible, Color, Pixels) = (true, stroke.Color, stroke.Pixels);

    public static ViewportLineStyle Read(DisplayPipelineAttributes attributes, ViewportLine channel)
        => channel switch {
            ViewportLine.Surface => Styled(attributes.ShowSurfaceEdges && attributes.ShowSurfaceEdge, attributes.SurfaceEdgeThickness,
                Fixed(attributes.SurfaceEdgeColor, attributes.SurfaceEdgeColorUsage is DisplayPipelineAttributes.SurfaceEdgeColorUse.SingleColorForAll),
                attributes.GetSurfaceEdgeThicknessUsage() is DisplayPipelineAttributes.SurfaceThicknessUse.Pixels ? ViewportLineWidth.Pixels : ViewportLineWidth.Object,
                attributes.SurfaceEdgeThicknessScale, attributes.SurfaceEdgeApplyPattern),
            ViewportLine.NakedSurface => Styled(attributes.ShowSurfaceEdges && attributes.ShowSurfaceNakedEdge, attributes.SurfaceNakedEdgeThickness,
                Fixed(attributes.SurfaceNakedEdgeColor, attributes.SurfaceNakedEdgeColorUsage is DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.SingleColorForAll),
                attributes.GetSurfaceNakedEdgeThicknessUsage() switch {
                    DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.Pixels => ViewportLineWidth.Pixels,
                    DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.UseSurfaceEdgeSettings => ViewportLineWidth.Surface,
                    _ => ViewportLineWidth.Object,
                }, attributes.SurfaceNakedEdgeThicknessScale, attributes.SurfaceNakedEdgeApplyPattern),
            ViewportLine.Mesh => Styled(attributes.ShowMeshEdges, attributes.MeshEdgeThickness, Fixed(attributes.MeshEdgeColor, attributes.MeshEdgeColorReduction is 0)),
            ViewportLine.NakedMesh => Styled(attributes.ShowMeshNakedEdges, attributes.MeshNakedEdgeThickness,
                Fixed(attributes.MeshNakedEdgeColor, attributes.MeshNakedEdgeColorReduction is 0)),
            ViewportLine.NonmanifoldMesh => Styled(attributes.ShowMeshNonmanifoldEdges, attributes.MeshNonmanifoldEdgeThickness,
                Fixed(attributes.MeshNonmanifoldEdgeColor, attributes.MeshNonmanifoldEdgeColorReduction is 0)),
            ViewportLine.MeshWires => Styled(attributes.MeshSpecificAttributes.ShowMeshWires, attributes.MeshSpecificAttributes.MeshWireThickness,
                attributes.MeshSpecificAttributes.AllMeshWiresColor),
            ViewportLine.SmoothSubD => SubD(attributes.ShowSubDEdges, attributes.SubDSmoothInteriorEdgeThickness, attributes.SubDSmoothInteriorEdgeColor,
                attributes.SubDSmoothInteriorEdgeColorUsage, attributes.SubDSmoothInteriorThicknessUsage, attributes.SubDSmoothInteriorThicknessScale, attributes.SubDSmoothInteriorApplyPattern),
            ViewportLine.CreaseSubD => SubD(attributes.ShowSubDCreases, attributes.SubDCreaseInteriorEdgeThickness, attributes.SubDCreaseInteriorEdgeColor,
                attributes.SubDCreaseInteriorEdgeColorUsage, attributes.SubDCreaseInteriorThicknessUsage, attributes.SubDCreaseInteriorThicknessScale, attributes.SubDCreaseInteriorApplyPattern),
            ViewportLine.BoundarySubD => SubD(attributes.ShowSubDBoundary, attributes.SubDBoundaryEdgeThickness, attributes.SubDBoundaryEdgeColor,
                attributes.SubDBoundaryEdgeColorUsage, attributes.SubDBoundaryThicknessUsage, attributes.SubDBoundaryThicknessScale, attributes.SubDBoundaryApplyPattern),
            ViewportLine.NonmanifoldSubD => SubD(attributes.ShowSubDNonmanifoldEdges, attributes.SubDNonManifoldEdgeThickness, attributes.SubDNonManifoldEdgeColor,
                attributes.SubDNonManifoldEdgeColorUsage, attributes.SubDNonManifoldThicknessUsage, attributes.SubDNonManifoldThicknessScale, attributes.SubDNonManifoldApplyPattern),
        };

    private static ViewportLineStyle SubD(bool shown, float width, Color color, DisplayPipelineAttributes.SubDEdgeColorUse colorSource,
        DisplayPipelineAttributes.SubDThicknessUse widthSource, float scale, bool pattern)
        => Styled(shown, width, Fixed(color, colorSource is DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll),
            widthSource is DisplayPipelineAttributes.SubDThicknessUse.Pixels ? ViewportLineWidth.Pixels : ViewportLineWidth.Object, scale, pattern);

    private static ViewportLineStyle Styled(bool shown, float width, Option<Color> color, Option<ViewportLineWidth> source = default,
        Option<float> scale = default, Option<bool> pattern = default)
        => new() { Visible = shown, Pixels = width, Color = color, WidthSource = source, ObjectScale = scale, ApplyPattern = pattern };

    private static Option<Color> Fixed(Color color, bool useFixed) => useFixed ? Some(color) : None;
}

public sealed record ViewportTechnicalLine {
    public Option<bool> Visible { get; init; }
    public Option<Color> Color { get; init; }
    public Option<int> Pixels { get; init; }
    public Option<bool> UseObjectColor { get; init; }

    public ViewportTechnicalLine() { }
    public ViewportTechnicalLine(ViewportStroke stroke) => (Visible, Color, Pixels) = (true, stroke.Color, stroke.Pixels);

    public static ViewportTechnicalLine Read(DisplayPipelineAttributes attributes, ModeTable table, TechnicalLine line) {
        Option<bool> fixedColor = line.ColorSource.Read(table);
        return new() {
            Visible = line.Shown(attributes),
            Color = fixedColor.Exists(static value => value) ? line.Color.Read(table) : None,
            Pixels = line.Thickness.Read(table),
            UseObjectColor = fixedColor.Map(static value => !value),
        };
    }

    internal DisplayModeAppearance Lower(TechnicalLine line)
        => (Visible || Color.Map(static _ => true) || Pixels.Map(static _ => true)).Match(line.Visibility.Set, static () => DisplayModeAppearance.Empty)
           + (UseObjectColor.Map(static used => !used) || Color.Map(static _ => true)).Match(line.ColorSource.Set, static () => DisplayModeAppearance.Empty)
           + Color.Match(line.Color.Set, static () => DisplayModeAppearance.Empty)
           + Pixels.Match(line.Thickness.Set, static () => DisplayModeAppearance.Empty);

    internal static DisplayModeAppearance Reset(TechnicalLine line)
        => line.Visibility.Reset() + line.ColorSource.Reset() + line.Color.Reset() + line.Thickness.Reset();
}

public sealed record ViewportEdges {
    public Option<ViewportStroke> Surface { get; init; }
    public Option<ViewportStroke> NakedSurface { get; init; }
    public Option<ViewportStroke> Mesh { get; init; }
    public Option<ViewportStroke> NakedMesh { get; init; }
    public Option<ViewportStroke> NonmanifoldMesh { get; init; }
    public Option<ViewportStroke> MeshWires { get; init; }
    public Option<ViewportStroke> SmoothSubD { get; init; }
    public Option<ViewportStroke> CreaseSubD { get; init; }
    public Option<ViewportStroke> BoundarySubD { get; init; }
    public Option<ViewportStroke> NonmanifoldSubD { get; init; }

    public Step<DisplayModeDescription> Appearance => DisplayModes.Attributes(Apply);

    internal void Apply(DisplayPipelineAttributes attributes) => Seq(
        (ViewportLine.Surface, Surface), (ViewportLine.NakedSurface, NakedSurface),
        (ViewportLine.Mesh, Mesh), (ViewportLine.NakedMesh, NakedMesh), (ViewportLine.NonmanifoldMesh, NonmanifoldMesh), (ViewportLine.MeshWires, MeshWires),
        (ViewportLine.SmoothSubD, SmoothSubD), (ViewportLine.CreaseSubD, CreaseSubD), (ViewportLine.BoundarySubD, BoundarySubD),
        (ViewportLine.NonmanifoldSubD, NonmanifoldSubD))
        .Iter(entry => ViewportStyle.Applied(entry.Item1, entry.Item2.Map(static stroke => new ViewportLineStyle(stroke))
            .IfNone(static () => new ViewportLineStyle { Visible = false }), attributes));
}

public sealed partial record ViewportStyle {
    private sealed record LineChannel(Action<DisplayPipelineAttributes, bool> Visibility,
        Action<DisplayPipelineAttributes, Color> Color, Action<DisplayPipelineAttributes, float> Width,
        Action<DisplayPipelineAttributes, ViewportLineWidth>? WidthSource = null, Action<DisplayPipelineAttributes, float>? Scale = null,
        Action<DisplayPipelineAttributes, bool>? Pattern = null, bool SharesSurface = false) {
        private static Option<ViewportLineWidth> Source(ViewportLineStyle style)
            => style.WidthSource || style.ObjectScale.Map(static _ => ViewportLineWidth.Object) || style.Pixels.Map(static _ => ViewportLineWidth.Pixels);

        internal void Apply(ViewportLineStyle style, DisplayPipelineAttributes attributes) {
            (style.Visible || style.Color.Map(static _ => true) || style.Pixels.Map(static _ => true)).Iter(value => Visibility(attributes, value));
            style.Color.Iter(value => Color(attributes, value));
            Source(style).Iter(value => WidthSource?.Invoke(attributes, value));
            style.Pixels.Iter(value => Width(attributes, value));
            style.ObjectScale.Iter(value => Scale?.Invoke(attributes, value));
            style.ApplyPattern.Iter(value => Pattern?.Invoke(attributes, value));
        }

        internal StyleSlot<ViewportLineStyle> Slot(Func<DisplayModeAppearance> reset) => new(value => new([Step.Write<DisplayModeDescription>(draft =>
            Source(value).Exists(source => source switch {
                ViewportLineWidth.Pixels => false,
                ViewportLineWidth.Object => WidthSource is null,
                ViewportLineWidth.Surface => !SharesSurface,
            }) || (value.ObjectScale.IsSome && Scale is null) || (value.ApplyPattern.IsSome && Pattern is null)
                ? IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, value))
                : IO.lift(() => Apply(value, draft.DisplayAttributes)))], []), reset);
    }

    private static int PixelCount(float width) => int.CreateSaturating(float.Round(width, MidpointRounding.AwayFromZero));

    private static readonly HashMap<ViewportLine, LineChannel> s_lines = HashMap<ViewportLine, LineChannel>(
        (ViewportLine.Surface, new(
            static (attributes, value) => (attributes.ShowSurfaceEdge, attributes.ShowSurfaceEdges) = (value, value || attributes.ShowSurfaceNakedEdge),
            static (attributes, value) => (attributes.SurfaceEdgeColorUsage, attributes.SurfaceEdgeColor, attributes.SurfaceEdgeColorReductionPercent)
                = (DisplayPipelineAttributes.SurfaceEdgeColorUse.SingleColorForAll, value, 0),
            static (attributes, value) => attributes.SurfaceEdgeThickness = PixelCount(value),
            static (attributes, value) => attributes.SetSurfaceEdgeThicknessUsage(value is ViewportLineWidth.Pixels
                ? DisplayPipelineAttributes.SurfaceThicknessUse.Pixels : DisplayPipelineAttributes.SurfaceThicknessUse.ObjectWidth),
            static (attributes, value) => attributes.SurfaceEdgeThicknessScale = value,
            static (attributes, value) => attributes.SurfaceEdgeApplyPattern = value)),
        (ViewportLine.NakedSurface, new(
            static (attributes, value) => (attributes.ShowSurfaceNakedEdge, attributes.ShowSurfaceEdges) = (value, value || attributes.ShowSurfaceEdge),
            static (attributes, value) => (attributes.SurfaceNakedEdgeColorUsage, attributes.SurfaceNakedEdgeColor, attributes.SurfaceNakedEdgeColorReductionPercent)
                = (DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.SingleColorForAll, value, 0),
            static (attributes, value) => attributes.SurfaceNakedEdgeThickness = PixelCount(value),
            static (attributes, value) => attributes.SetSurfaceNakedEdgeThicknessUsage(value switch {
                ViewportLineWidth.Pixels => DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.Pixels,
                ViewportLineWidth.Object => DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.ObjectWidth,
                ViewportLineWidth.Surface => DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.UseSurfaceEdgeSettings,
            }),
            static (attributes, value) => attributes.SurfaceNakedEdgeThicknessScale = value,
            static (attributes, value) => attributes.SurfaceNakedEdgeApplyPattern = value, SharesSurface: true)),
        (ViewportLine.Mesh, new(
            static (attributes, value) => attributes.ShowMeshEdges = value,
            static (attributes, value) => (attributes.MeshEdgeColor, attributes.MeshEdgeColorReduction) = (value, 0),
            static (attributes, value) => attributes.MeshEdgeThickness = PixelCount(value))),
        (ViewportLine.NakedMesh, new(
            static (attributes, value) => attributes.ShowMeshNakedEdges = value,
            static (attributes, value) => (attributes.MeshNakedEdgeColor, attributes.MeshNakedEdgeColorReduction) = (value, 0),
            static (attributes, value) => attributes.MeshNakedEdgeThickness = PixelCount(value))),
        (ViewportLine.NonmanifoldMesh, new(
            static (attributes, value) => attributes.ShowMeshNonmanifoldEdges = value,
            static (attributes, value) => (attributes.MeshNonmanifoldEdgeColor, attributes.MeshNonmanifoldEdgeColorReduction) = (value, 0),
            static (attributes, value) => attributes.MeshNonmanifoldEdgeThickness = PixelCount(value))),
        (ViewportLine.MeshWires, new(
            static (attributes, value) => attributes.MeshSpecificAttributes.ShowMeshWires = value,
            static (attributes, value) => attributes.MeshSpecificAttributes.AllMeshWiresColor = value,
            static (attributes, value) => attributes.MeshSpecificAttributes.MeshWireThickness = PixelCount(value))),
        (ViewportLine.SmoothSubD, new(
            static (attributes, value) => attributes.ShowSubDEdges = value,
            static (attributes, value) => (attributes.SubDSmoothInteriorEdgeColorUsage, attributes.SubDSmoothInteriorEdgeColor, attributes.SubDSmoothInteriorColorReduction)
                = (DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll, value, 0),
            static (attributes, value) => attributes.SubDSmoothInteriorEdgeThickness = value,
            static (attributes, value) => attributes.SubDSmoothInteriorThicknessUsage = value is ViewportLineWidth.Pixels
                ? DisplayPipelineAttributes.SubDThicknessUse.Pixels : DisplayPipelineAttributes.SubDThicknessUse.ObjectWidth,
            static (attributes, value) => attributes.SubDSmoothInteriorThicknessScale = value,
            static (attributes, value) => attributes.SubDSmoothInteriorApplyPattern = value)),
        (ViewportLine.CreaseSubD, new(
            static (attributes, value) => attributes.ShowSubDCreases = value,
            static (attributes, value) => (attributes.SubDCreaseInteriorEdgeColorUsage, attributes.SubDCreaseInteriorEdgeColor, attributes.SubDCreaseInteriorColorReduction)
                = (DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll, value, 0),
            static (attributes, value) => attributes.SubDCreaseInteriorEdgeThickness = value,
            static (attributes, value) => attributes.SubDCreaseInteriorThicknessUsage = value is ViewportLineWidth.Pixels
                ? DisplayPipelineAttributes.SubDThicknessUse.Pixels : DisplayPipelineAttributes.SubDThicknessUse.ObjectWidth,
            static (attributes, value) => attributes.SubDCreaseInteriorThicknessScale = value,
            static (attributes, value) => attributes.SubDCreaseInteriorApplyPattern = value)),
        (ViewportLine.BoundarySubD, new(
            static (attributes, value) => attributes.ShowSubDBoundary = value,
            static (attributes, value) => (attributes.SubDBoundaryEdgeColorUsage, attributes.SubDBoundaryEdgeColor, attributes.SubDBoundaryColorReduction)
                = (DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll, value, 0),
            static (attributes, value) => attributes.SubDBoundaryEdgeThickness = value,
            static (attributes, value) => attributes.SubDBoundaryThicknessUsage = value is ViewportLineWidth.Pixels
                ? DisplayPipelineAttributes.SubDThicknessUse.Pixels : DisplayPipelineAttributes.SubDThicknessUse.ObjectWidth,
            static (attributes, value) => attributes.SubDBoundaryThicknessScale = value,
            static (attributes, value) => attributes.SubDBoundaryApplyPattern = value)),
        (ViewportLine.NonmanifoldSubD, new(
            static (attributes, value) => attributes.ShowSubDNonmanifoldEdges = value,
            static (attributes, value) => (attributes.SubDNonManifoldEdgeColorUsage, attributes.SubDNonManifoldEdgeColor, attributes.SubDNonManifoldColorReduction)
                = (DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll, value, 0),
            static (attributes, value) => attributes.SubDNonManifoldEdgeThickness = value,
            static (attributes, value) => attributes.SubDNonManifoldThicknessUsage = value is ViewportLineWidth.Pixels
                ? DisplayPipelineAttributes.SubDThicknessUse.Pixels : DisplayPipelineAttributes.SubDThicknessUse.ObjectWidth,
            static (attributes, value) => attributes.SubDNonManifoldThicknessScale = value,
            static (attributes, value) => attributes.SubDNonManifoldApplyPattern = value)));

    private static readonly HashMap<ViewportLine, StyleSlot<ViewportLineStyle>> s_lineSlots =
        toHashMap(s_lines.AsIterable().Map(static item => (item.Key, item.Value.Slot(() => Restore(item.Key)))));

    private static readonly HashMap<TechnicalLine, StyleSlot<ViewportTechnicalLine>> s_technicalSlots =
        toHashMap(toSeq(TechnicalLine.Items).Map(static line => (line,
            new StyleSlot<ViewportTechnicalLine>(value => value.Lower(line), () => ViewportTechnicalLine.Reset(line)))));

    public static StyleSlot<ViewportEdges> Lines { get; } = new(static value => new([value.Appearance], []),
        static () => toSeq(Enum.GetValues<ViewportLine>()).Fold(DisplayModeAppearance.Empty, static (appearance, line) => appearance + Restore(line)));

    private static DisplayModeAppearance Restore<T>(Func<DisplayPipelineAttributes, T> read, Action<DisplayPipelineAttributes, T> write)
        => new ModeSetting<T>(read, write).Reset();

    private static DisplayModeAppearance Restore(ViewportLine line) => line switch {
        ViewportLine.Surface => Restore(static attributes => (attributes.ShowSurfaceEdge, attributes.ShowSurfaceEdges, attributes.SurfaceEdgeColorUsage,
                attributes.SurfaceEdgeColor, attributes.SurfaceEdgeColorReductionPercent, attributes.SurfaceEdgeThickness,
                attributes.GetSurfaceEdgeThicknessUsage(), attributes.SurfaceEdgeThicknessScale, attributes.SurfaceEdgeApplyPattern),
            static (attributes, held) => {
                (attributes.ShowSurfaceEdge, attributes.ShowSurfaceEdges, attributes.SurfaceEdgeColorUsage, attributes.SurfaceEdgeColor,
                    attributes.SurfaceEdgeColorReductionPercent, attributes.SurfaceEdgeThickness) =
                    (held.ShowSurfaceEdge, held.ShowSurfaceEdges, held.SurfaceEdgeColorUsage, held.SurfaceEdgeColor,
                        held.SurfaceEdgeColorReductionPercent, held.SurfaceEdgeThickness);
                (attributes.SurfaceEdgeThicknessScale, attributes.SurfaceEdgeApplyPattern) = (held.SurfaceEdgeThicknessScale, held.SurfaceEdgeApplyPattern);
                attributes.SetSurfaceEdgeThicknessUsage(held.Item7);
            }),
        ViewportLine.NakedSurface => Restore(static attributes => (attributes.ShowSurfaceNakedEdge, attributes.ShowSurfaceEdges, attributes.SurfaceNakedEdgeColorUsage,
                attributes.SurfaceNakedEdgeColor, attributes.SurfaceNakedEdgeColorReductionPercent, attributes.SurfaceNakedEdgeThickness,
                attributes.GetSurfaceNakedEdgeThicknessUsage(), attributes.SurfaceNakedEdgeThicknessScale, attributes.SurfaceNakedEdgeApplyPattern),
            static (attributes, held) => {
                (attributes.ShowSurfaceNakedEdge, attributes.ShowSurfaceEdges, attributes.SurfaceNakedEdgeColorUsage, attributes.SurfaceNakedEdgeColor,
                    attributes.SurfaceNakedEdgeColorReductionPercent, attributes.SurfaceNakedEdgeThickness) =
                    (held.ShowSurfaceNakedEdge, held.ShowSurfaceEdges, held.SurfaceNakedEdgeColorUsage, held.SurfaceNakedEdgeColor,
                        held.SurfaceNakedEdgeColorReductionPercent, held.SurfaceNakedEdgeThickness);
                (attributes.SurfaceNakedEdgeThicknessScale, attributes.SurfaceNakedEdgeApplyPattern) = (held.SurfaceNakedEdgeThicknessScale, held.SurfaceNakedEdgeApplyPattern);
                attributes.SetSurfaceNakedEdgeThicknessUsage(held.Item7);
            }),
        ViewportLine.Mesh => Restore(static attributes => (attributes.ShowMeshEdges, attributes.MeshEdgeColor, attributes.MeshEdgeColorReduction, attributes.MeshEdgeThickness),
            static (attributes, held) => (attributes.ShowMeshEdges, attributes.MeshEdgeColor, attributes.MeshEdgeColorReduction, attributes.MeshEdgeThickness) = held),
        ViewportLine.NakedMesh => Restore(static attributes => (attributes.ShowMeshNakedEdges, attributes.MeshNakedEdgeColor, attributes.MeshNakedEdgeColorReduction, attributes.MeshNakedEdgeThickness),
            static (attributes, held) => (attributes.ShowMeshNakedEdges, attributes.MeshNakedEdgeColor, attributes.MeshNakedEdgeColorReduction, attributes.MeshNakedEdgeThickness) = held),
        ViewportLine.NonmanifoldMesh => Restore(static attributes => (attributes.ShowMeshNonmanifoldEdges, attributes.MeshNonmanifoldEdgeColor, attributes.MeshNonmanifoldEdgeColorReduction, attributes.MeshNonmanifoldEdgeThickness),
            static (attributes, held) => (attributes.ShowMeshNonmanifoldEdges, attributes.MeshNonmanifoldEdgeColor, attributes.MeshNonmanifoldEdgeColorReduction, attributes.MeshNonmanifoldEdgeThickness) = held),
        ViewportLine.MeshWires => Restore(static attributes => (attributes.MeshSpecificAttributes.ShowMeshWires,
                attributes.MeshSpecificAttributes.AllMeshWiresColor, attributes.MeshSpecificAttributes.MeshWireThickness),
            static (attributes, held) => (attributes.MeshSpecificAttributes.ShowMeshWires, attributes.MeshSpecificAttributes.AllMeshWiresColor,
                attributes.MeshSpecificAttributes.MeshWireThickness) = held),
        ViewportLine.SmoothSubD => Restore(static attributes => (attributes.ShowSubDEdges, attributes.SubDSmoothInteriorEdgeColorUsage,
                attributes.SubDSmoothInteriorEdgeColor, attributes.SubDSmoothInteriorColorReduction, attributes.SubDSmoothInteriorEdgeThickness,
                attributes.SubDSmoothInteriorThicknessUsage, attributes.SubDSmoothInteriorThicknessScale, attributes.SubDSmoothInteriorApplyPattern),
            static (attributes, held) => (attributes.ShowSubDEdges, attributes.SubDSmoothInteriorEdgeColorUsage, attributes.SubDSmoothInteriorEdgeColor,
                attributes.SubDSmoothInteriorColorReduction, attributes.SubDSmoothInteriorEdgeThickness, attributes.SubDSmoothInteriorThicknessUsage,
                attributes.SubDSmoothInteriorThicknessScale, attributes.SubDSmoothInteriorApplyPattern) = held),
        ViewportLine.CreaseSubD => Restore(static attributes => (attributes.ShowSubDCreases, attributes.SubDCreaseInteriorEdgeColorUsage,
                attributes.SubDCreaseInteriorEdgeColor, attributes.SubDCreaseInteriorColorReduction, attributes.SubDCreaseInteriorEdgeThickness,
                attributes.SubDCreaseInteriorThicknessUsage, attributes.SubDCreaseInteriorThicknessScale, attributes.SubDCreaseInteriorApplyPattern),
            static (attributes, held) => (attributes.ShowSubDCreases, attributes.SubDCreaseInteriorEdgeColorUsage, attributes.SubDCreaseInteriorEdgeColor,
                attributes.SubDCreaseInteriorColorReduction, attributes.SubDCreaseInteriorEdgeThickness, attributes.SubDCreaseInteriorThicknessUsage,
                attributes.SubDCreaseInteriorThicknessScale, attributes.SubDCreaseInteriorApplyPattern) = held),
        ViewportLine.BoundarySubD => Restore(static attributes => (attributes.ShowSubDBoundary, attributes.SubDBoundaryEdgeColorUsage,
                attributes.SubDBoundaryEdgeColor, attributes.SubDBoundaryColorReduction, attributes.SubDBoundaryEdgeThickness,
                attributes.SubDBoundaryThicknessUsage, attributes.SubDBoundaryThicknessScale, attributes.SubDBoundaryApplyPattern),
            static (attributes, held) => (attributes.ShowSubDBoundary, attributes.SubDBoundaryEdgeColorUsage, attributes.SubDBoundaryEdgeColor,
                attributes.SubDBoundaryColorReduction, attributes.SubDBoundaryEdgeThickness, attributes.SubDBoundaryThicknessUsage,
                attributes.SubDBoundaryThicknessScale, attributes.SubDBoundaryApplyPattern) = held),
        ViewportLine.NonmanifoldSubD => Restore(static attributes => (attributes.ShowSubDNonmanifoldEdges, attributes.SubDNonManifoldEdgeColorUsage,
                attributes.SubDNonManifoldEdgeColor, attributes.SubDNonManifoldColorReduction, attributes.SubDNonManifoldEdgeThickness,
                attributes.SubDNonManifoldThicknessUsage, attributes.SubDNonManifoldThicknessScale, attributes.SubDNonManifoldApplyPattern),
            static (attributes, held) => (attributes.ShowSubDNonmanifoldEdges, attributes.SubDNonManifoldEdgeColorUsage, attributes.SubDNonManifoldEdgeColor,
                attributes.SubDNonManifoldColorReduction, attributes.SubDNonManifoldEdgeThickness, attributes.SubDNonManifoldThicknessUsage,
                attributes.SubDNonManifoldThicknessScale, attributes.SubDNonManifoldApplyPattern) = held),
    };

    public static StyleSlot<ViewportLineStyle> Line(ViewportLine line) => s_lineSlots[line];

    public static StyleSlot<ViewportTechnicalLine> Line(TechnicalLine line) => s_technicalSlots[line];

    internal static void Applied(ViewportLine line, ViewportLineStyle style, DisplayPipelineAttributes attributes)
        => s_lines[line].Apply(style, attributes);
}
