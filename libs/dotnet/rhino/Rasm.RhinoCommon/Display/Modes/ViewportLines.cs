using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ViewportLineSource {
    Object,
    Fixed,
    SurfaceEdge,
    Isocurve,
}

public sealed record ViewportLineStyle {
    public Option<bool> Visible { get; init; }
    public Option<ViewportLineSource> ColorSource { get; init; }
    public Option<Color> Color { get; init => field = value.Unnamed(); }
    [Range(0, 100)] public Option<int> Darkening { get; init; }
    public Option<ViewportLineSource> WidthSource { get; init; }
    public Option<float> Pixels { get; init; }
    public Option<float> ObjectScale { get; init; }
    public Option<bool> ApplyPattern { get; init; }

    internal bool IsHidden => Visible.Exists(static shown => !shown);
    internal bool IsFixed => ColorSource.Map(static source => source is ViewportLineSource.Fixed).IfNone(() => Color.IsSome && Darkening.ForAll(static share => share is 0));

    public static ViewportLineStyle Of(Color color, float pixels) => new() { Visible = true, Color = color, Pixels = pixels };

    internal ViewportLineStyle Implied()
        => this with {
            Visible = Visible || Color.Map(static _ => true) || Pixels.Map(static _ => true),
            ColorSource = ColorSource || Color.Map(static _ => ViewportLineSource.Fixed),
            Darkening = Darkening || Color.Map(static _ => 0),
            WidthSource = WidthSource || ObjectScale.Map(static _ => ViewportLineSource.Object) || Pixels.Map(static _ => ViewportLineSource.Fixed),
        };
}

public sealed record ViewportLines {
    private sealed record Channel(
        Func<ViewportLines, ViewportLineStyle> Held, Func<ViewportLines, ViewportLineStyle, ViewportLines> With,
        Func<DisplayPipelineAttributes, ViewportLineStyle> Read, Action<DisplayPipelineAttributes, ViewportLineStyle> Write) {
        internal Seq<ViewportLineSource> Colors { get; init; }
        internal Seq<ViewportLineSource> Widths { get; init; }
        internal bool Darkens { get; init; }
        internal bool Patterned { get; init; }
        internal Option<TechnicalRows> Technical { get; init; }

        internal Fin<Unit> Apply(ViewportLines lines, DisplayPipelineAttributes attributes) {
            ViewportLineStyle style = Held(lines);
            return Fault.Unless(style.ColorSource.ForAll(source => source is ViewportLineSource.Fixed || Colors.Contains(source))
                    && style.WidthSource.ForAll(source => source is ViewportLineSource.Fixed || Widths.Contains(source))
                    && style.Darkening.ForAll(share => share is 0 || Darkens) && (style.ObjectScale.IsNone || Widths.Contains(ViewportLineSource.Object))
                    && (style.ApplyPattern.IsNone || Patterned), RhinoReason.Unsupported, style)
                .Map(_ => {
                    Write(attributes, style);
                    return unit;
                });
        }
    }

    private sealed record TechnicalRows(string Prefix, int Bit) {
        private static readonly Option<string> s_section = @"Objects\Technical";
        private static readonly ModeKey s_usage = new(s_section, "TechnicalUsageMask");

        private ModeKey Thickness => new(s_section, $"{Prefix}Thickness");
        private ModeKey Color => new(s_section, $"{Prefix}Color");

        internal ViewportLineStyle Read(ViewportLineStyle style, ModeTable rows)
            => style with {
                Pixels = rows.Rows.Find(Thickness).Bind(ModeValue.Number<float>),
                Color = rows.Rows.Find(Color).Bind(ModeValue.ReadColor),
                ColorSource = rows.Rows.Find(s_usage).Bind(ModeValue.Number<int>).Map(mask => (mask & Bit) is 0 ? ViewportLineSource.Object : ViewportLineSource.Fixed),
            };

        internal Seq<(ModeKey Key, ModeValue Value)> Write(ViewportLineStyle style)
            => style.Pixels.Map(value => (Thickness, (ModeValue)new ModeValue.Whole(PixelCount(value)))).ToSeq()
                + style.Color.Map(value => (Color, (ModeValue)new ModeValue.Colour(value))).ToSeq()
                + style.ColorSource.Map(value => (s_usage, (ModeValue)new ModeValue.Bits(value is ViewportLineSource.Fixed ? Bit : 0, Bit))).ToSeq();
    }

    public ViewportLineStyle Silhouettes { get; init; } = new();
    public ViewportLineStyle TechnicalEdges { get; init; } = new();
    public ViewportLineStyle Creases { get; init; } = new();
    public ViewportLineStyle Intersections { get; init; } = new();
    public ViewportLineStyle Seams { get; init; } = new();
    public ViewportLineStyle HiddenLines { get; init; } = new();
    public ViewportLineStyle SurfaceEdges { get; init; } = new();
    public ViewportLineStyle NakedEdges { get; init; } = new();
    public ViewportLineStyle MeshEdges { get; init; } = new();
    public ViewportLineStyle NakedMeshEdges { get; init; } = new();
    public ViewportLineStyle NonmanifoldMeshEdges { get; init; } = new();
    public ViewportLineStyle MeshWires { get; init; } = new();
    public ViewportLineStyle SubDEdges { get; init; } = new();
    public ViewportLineStyle SubDCreases { get; init; } = new();
    public ViewportLineStyle SubDBoundaries { get; init; } = new();
    public ViewportLineStyle NonmanifoldSubDEdges { get; init; } = new();
    public ViewportLineStyle Curves { get; init; } = new();

    internal Option<Color> Ink => s_channels.Map(channel => channel.Held(this)).Filter(static line => line is { IsHidden: false, IsFixed: true }).Choose(static line => line.Color).Head;

    // --- [CHANNELS]

    private static readonly ViewportLineStyle s_empty = new();

    private static readonly Seq<Channel> s_channels = [
        Technical("TSi", 4, static lines => lines.Silhouettes, static (lines, line) => lines with { Silhouettes = line },
            static attributes => attributes.ShowSilhouttes, static (attributes, shown) => attributes.ShowSilhouttes = shown),
        Technical("TE", 2, static lines => lines.TechnicalEdges, static (lines, line) => lines with { TechnicalEdges = line },
            static attributes => attributes.ShowEdges, static (attributes, shown) => attributes.ShowEdges = shown),
        Technical("TC", 8, static lines => lines.Creases, static (lines, line) => lines with { Creases = line },
            static attributes => attributes.ShowCreases, static (attributes, shown) => attributes.ShowCreases = shown),
        Technical("TI", 32, static lines => lines.Intersections, static (lines, line) => lines with { Intersections = line },
            static attributes => attributes.ShowIntersections, static (attributes, shown) => attributes.ShowIntersections = shown),
        Technical("TS", 16, static lines => lines.Seams, static (lines, line) => lines with { Seams = line },
            static attributes => attributes.ShowSeams, static (attributes, shown) => attributes.ShowSeams = shown),
        Technical("TH", 1, static lines => lines.HiddenLines, static (lines, line) => lines with { HiddenLines = line },
            static attributes => attributes.ShowHiddenLines, static (attributes, shown) => attributes.ShowHiddenLines = shown),
        new(static lines => lines.SurfaceEdges, static (lines, line) => lines with { SurfaceEdges = line },
            static attributes => new() {
                Visible = attributes.ShowSurfaceEdges && attributes.ShowSurfaceEdge, Color = attributes.SurfaceEdgeColor, Darkening = attributes.SurfaceEdgeColorReductionPercent,
                ColorSource = attributes.SurfaceEdgeColorUsage switch {
                    DisplayPipelineAttributes.SurfaceEdgeColorUse.ObjectColor => ViewportLineSource.Object,
                    DisplayPipelineAttributes.SurfaceEdgeColorUse.IsocurveColor => ViewportLineSource.Isocurve,
                    _ => ViewportLineSource.Fixed,
                },
                WidthSource = attributes.GetSurfaceEdgeThicknessUsage() is DisplayPipelineAttributes.SurfaceThicknessUse.Pixels ? ViewportLineSource.Fixed : ViewportLineSource.Object,
                Pixels = attributes.SurfaceEdgeThickness, ObjectScale = attributes.SurfaceEdgeThicknessScale, ApplyPattern = attributes.SurfaceEdgeApplyPattern,
            },
            static (attributes, line) => {
                line.Visible.Iter(value => (attributes.ShowSurfaceEdge, attributes.ShowSurfaceEdges) = (value, value || attributes.ShowSurfaceNakedEdge));
                line.ColorSource.Iter(value => attributes.SurfaceEdgeColorUsage = value switch {
                    ViewportLineSource.Object => DisplayPipelineAttributes.SurfaceEdgeColorUse.ObjectColor,
                    ViewportLineSource.Isocurve => DisplayPipelineAttributes.SurfaceEdgeColorUse.IsocurveColor,
                    _ => DisplayPipelineAttributes.SurfaceEdgeColorUse.SingleColorForAll,
                });
                line.Color.Iter(value => attributes.SurfaceEdgeColor = value);
                line.Darkening.Iter(value => attributes.SurfaceEdgeColorReductionPercent = value);
                line.WidthSource.Iter(value => attributes.SetSurfaceEdgeThicknessUsage(value is ViewportLineSource.Fixed
                    ? DisplayPipelineAttributes.SurfaceThicknessUse.Pixels : DisplayPipelineAttributes.SurfaceThicknessUse.ObjectWidth));
                line.Pixels.Iter(value => attributes.SurfaceEdgeThickness = PixelCount(value));
                line.ObjectScale.Iter(value => attributes.SurfaceEdgeThicknessScale = value);
                line.ApplyPattern.Iter(value => attributes.SurfaceEdgeApplyPattern = value);
            }) { Colors = [ViewportLineSource.Object, ViewportLineSource.Isocurve], Widths = [ViewportLineSource.Object], Darkens = true, Patterned = true },
        new(static lines => lines.NakedEdges, static (lines, line) => lines with { NakedEdges = line },
            static attributes => new() {
                Visible = attributes.ShowSurfaceEdges && attributes.ShowSurfaceNakedEdge, Color = attributes.SurfaceNakedEdgeColor,
                Darkening = attributes.SurfaceNakedEdgeColorReductionPercent,
                ColorSource = attributes.SurfaceNakedEdgeColorUsage switch {
                    DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.UseSurfaceEdgeSettings => ViewportLineSource.SurfaceEdge,
                    DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.ObjectColor => ViewportLineSource.Object,
                    DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.IsoCurveColor => ViewportLineSource.Isocurve,
                    _ => ViewportLineSource.Fixed,
                },
                WidthSource = attributes.GetSurfaceNakedEdgeThicknessUsage() switch {
                    DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.UseSurfaceEdgeSettings => ViewportLineSource.SurfaceEdge,
                    DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.ObjectWidth => ViewportLineSource.Object,
                    _ => ViewportLineSource.Fixed,
                },
                Pixels = attributes.SurfaceNakedEdgeThickness, ObjectScale = attributes.SurfaceNakedEdgeThicknessScale, ApplyPattern = attributes.SurfaceNakedEdgeApplyPattern,
            },
            static (attributes, line) => {
                line.Visible.Iter(value => (attributes.ShowSurfaceNakedEdge, attributes.ShowSurfaceEdges) = (value, value || attributes.ShowSurfaceEdge));
                line.ColorSource.Iter(value => attributes.SurfaceNakedEdgeColorUsage = value switch {
                    ViewportLineSource.Object => DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.ObjectColor,
                    ViewportLineSource.SurfaceEdge => DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.UseSurfaceEdgeSettings,
                    ViewportLineSource.Isocurve => DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.IsoCurveColor,
                    _ => DisplayPipelineAttributes.SurfaceNakedEdgeColorUse.SingleColorForAll,
                });
                line.Color.Iter(value => attributes.SurfaceNakedEdgeColor = value);
                line.Darkening.Iter(value => attributes.SurfaceNakedEdgeColorReductionPercent = value);
                line.WidthSource.Iter(value => attributes.SetSurfaceNakedEdgeThicknessUsage(value switch {
                    ViewportLineSource.Object => DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.ObjectWidth,
                    ViewportLineSource.SurfaceEdge => DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.UseSurfaceEdgeSettings,
                    _ => DisplayPipelineAttributes.SurfaceNakedEdgeThicknessUse.Pixels,
                }));
                line.Pixels.Iter(value => attributes.SurfaceNakedEdgeThickness = PixelCount(value));
                line.ObjectScale.Iter(value => attributes.SurfaceNakedEdgeThicknessScale = value);
                line.ApplyPattern.Iter(value => attributes.SurfaceNakedEdgeApplyPattern = value);
            }) {
            Colors = [ViewportLineSource.Object, ViewportLineSource.SurfaceEdge, ViewportLineSource.Isocurve],
            Widths = [ViewportLineSource.Object, ViewportLineSource.SurfaceEdge], Darkens = true, Patterned = true,
        },
        new(static lines => lines.MeshEdges, static (lines, line) => lines with { MeshEdges = line },
            static attributes => new() {
                Visible = attributes.ShowMeshEdges, Color = attributes.MeshEdgeColor, Darkening = attributes.MeshEdgeColorReduction, Pixels = attributes.MeshEdgeThickness,
            },
            static (attributes, line) => {
                line.Visible.Iter(value => attributes.ShowMeshEdges = value);
                line.Color.Iter(value => attributes.MeshEdgeColor = value);
                line.Darkening.Iter(value => attributes.MeshEdgeColorReduction = value);
                line.Pixels.Iter(value => attributes.MeshEdgeThickness = PixelCount(value));
            }) { Darkens = true },
        new(static lines => lines.NakedMeshEdges, static (lines, line) => lines with { NakedMeshEdges = line },
            static attributes => new() {
                Visible = attributes.ShowMeshNakedEdges, Color = attributes.MeshNakedEdgeColor, Darkening = attributes.MeshNakedEdgeColorReduction,
                Pixels = attributes.MeshNakedEdgeThickness,
            },
            static (attributes, line) => {
                line.Visible.Iter(value => attributes.ShowMeshNakedEdges = value);
                line.Color.Iter(value => attributes.MeshNakedEdgeColor = value);
                line.Darkening.Iter(value => attributes.MeshNakedEdgeColorReduction = value);
                line.Pixels.Iter(value => attributes.MeshNakedEdgeThickness = PixelCount(value));
            }) { Darkens = true },
        new(static lines => lines.NonmanifoldMeshEdges, static (lines, line) => lines with { NonmanifoldMeshEdges = line },
            static attributes => new() {
                Visible = attributes.ShowMeshNonmanifoldEdges, Color = attributes.MeshNonmanifoldEdgeColor, Darkening = attributes.MeshNonmanifoldEdgeColorReduction,
                Pixels = attributes.MeshNonmanifoldEdgeThickness,
            },
            static (attributes, line) => {
                line.Visible.Iter(value => attributes.ShowMeshNonmanifoldEdges = value);
                line.Color.Iter(value => attributes.MeshNonmanifoldEdgeColor = value);
                line.Darkening.Iter(value => attributes.MeshNonmanifoldEdgeColorReduction = value);
                line.Pixels.Iter(value => attributes.MeshNonmanifoldEdgeThickness = PixelCount(value));
            }) { Darkens = true },
        new(static lines => lines.MeshWires, static (lines, line) => lines with { MeshWires = line },
            static attributes => new() {
                Visible = attributes.MeshSpecificAttributes.ShowMeshWires, Color = attributes.MeshSpecificAttributes.AllMeshWiresColor,
                Pixels = attributes.MeshSpecificAttributes.MeshWireThickness,
            },
            static (attributes, line) => {
                line.Visible.Iter(value => attributes.MeshSpecificAttributes.ShowMeshWires = value);
                line.Color.Iter(value => attributes.MeshSpecificAttributes.AllMeshWiresColor = value);
                line.Pixels.Iter(value => attributes.MeshSpecificAttributes.MeshWireThickness = PixelCount(value));
            }),
        SubD(static lines => lines.SubDEdges, static (lines, line) => lines with { SubDEdges = line },
            static attributes => (attributes.ShowSubDEdges, attributes.SubDSmoothInteriorEdgeColorUsage, attributes.SubDSmoothInteriorEdgeColor, attributes.SubDSmoothInteriorColorReduction,
                attributes.SubDSmoothInteriorThicknessUsage, attributes.SubDSmoothInteriorEdgeThickness, attributes.SubDSmoothInteriorThicknessScale, attributes.SubDSmoothInteriorApplyPattern),
            static (attributes, held) => (attributes.ShowSubDEdges, attributes.SubDSmoothInteriorEdgeColorUsage, attributes.SubDSmoothInteriorEdgeColor, attributes.SubDSmoothInteriorColorReduction,
                attributes.SubDSmoothInteriorThicknessUsage, attributes.SubDSmoothInteriorEdgeThickness, attributes.SubDSmoothInteriorThicknessScale, attributes.SubDSmoothInteriorApplyPattern) = held),
        SubD(static lines => lines.SubDCreases, static (lines, line) => lines with { SubDCreases = line },
            static attributes => (attributes.ShowSubDCreases, attributes.SubDCreaseInteriorEdgeColorUsage, attributes.SubDCreaseInteriorEdgeColor, attributes.SubDCreaseInteriorColorReduction,
                attributes.SubDCreaseInteriorThicknessUsage, attributes.SubDCreaseInteriorEdgeThickness, attributes.SubDCreaseInteriorThicknessScale, attributes.SubDCreaseInteriorApplyPattern),
            static (attributes, held) => (attributes.ShowSubDCreases, attributes.SubDCreaseInteriorEdgeColorUsage, attributes.SubDCreaseInteriorEdgeColor, attributes.SubDCreaseInteriorColorReduction,
                attributes.SubDCreaseInteriorThicknessUsage, attributes.SubDCreaseInteriorEdgeThickness, attributes.SubDCreaseInteriorThicknessScale, attributes.SubDCreaseInteriorApplyPattern) = held),
        SubD(static lines => lines.SubDBoundaries, static (lines, line) => lines with { SubDBoundaries = line },
            static attributes => (attributes.ShowSubDBoundary, attributes.SubDBoundaryEdgeColorUsage, attributes.SubDBoundaryEdgeColor, attributes.SubDBoundaryColorReduction,
                attributes.SubDBoundaryThicknessUsage, attributes.SubDBoundaryEdgeThickness, attributes.SubDBoundaryThicknessScale, attributes.SubDBoundaryApplyPattern),
            static (attributes, held) => (attributes.ShowSubDBoundary, attributes.SubDBoundaryEdgeColorUsage, attributes.SubDBoundaryEdgeColor, attributes.SubDBoundaryColorReduction,
                attributes.SubDBoundaryThicknessUsage, attributes.SubDBoundaryEdgeThickness, attributes.SubDBoundaryThicknessScale, attributes.SubDBoundaryApplyPattern) = held),
        SubD(static lines => lines.NonmanifoldSubDEdges, static (lines, line) => lines with { NonmanifoldSubDEdges = line },
            static attributes => (attributes.ShowSubDNonmanifoldEdges, attributes.SubDNonManifoldEdgeColorUsage, attributes.SubDNonManifoldEdgeColor, attributes.SubDNonManifoldColorReduction,
                attributes.SubDNonManifoldThicknessUsage, attributes.SubDNonManifoldEdgeThickness, attributes.SubDNonManifoldThicknessScale, attributes.SubDNonManifoldApplyPattern),
            static (attributes, held) => (attributes.ShowSubDNonmanifoldEdges, attributes.SubDNonManifoldEdgeColorUsage, attributes.SubDNonManifoldEdgeColor, attributes.SubDNonManifoldColorReduction,
                attributes.SubDNonManifoldThicknessUsage, attributes.SubDNonManifoldEdgeThickness, attributes.SubDNonManifoldThicknessScale, attributes.SubDNonManifoldApplyPattern) = held),
        new(static lines => lines.Curves, static (lines, line) => lines with { Curves = line },
            static attributes => new() {
                Visible = attributes.ShowCurves, Color = attributes.CurveColor, ColorSource = attributes.UseSingleCurveColor ? ViewportLineSource.Fixed : ViewportLineSource.Object,
                WidthSource = attributes.CurveThicknessUsage is DisplayPipelineAttributes.CurveThicknessUse.Pixels ? ViewportLineSource.Fixed : ViewportLineSource.Object,
                Pixels = attributes.CurveThickness, ObjectScale = attributes.CurveThicknessScale,
            },
            static (attributes, line) => {
                line.Visible.Iter(value => attributes.ShowCurves = value);
                line.ColorSource.Iter(value => attributes.UseSingleCurveColor = value is ViewportLineSource.Fixed);
                line.Color.Iter(value => attributes.CurveColor = value);
                line.WidthSource.Iter(value => attributes.SetCurveThicknessUsage(value is ViewportLineSource.Fixed
                    ? DisplayPipelineAttributes.CurveThicknessUse.Pixels : DisplayPipelineAttributes.CurveThicknessUse.ObjectWidth));
                line.Pixels.Iter(value => attributes.CurveThickness = PixelCount(value));
                line.ObjectScale.Iter(value => attributes.CurveThicknessScale = value);
            }) { Colors = [ViewportLineSource.Object], Widths = [ViewportLineSource.Object] },
    ];

    private static Channel Technical(string prefix, int bit, Func<ViewportLines, ViewportLineStyle> held, Func<ViewportLines, ViewportLineStyle, ViewportLines> with,
        Func<DisplayPipelineAttributes, bool> shown, Action<DisplayPipelineAttributes, bool> show)
        => new(held, with, attributes => new() { Visible = shown(attributes) }, (attributes, line) => line.Visible.Iter(value => show(attributes, value))) {
            Colors = [ViewportLineSource.Object], Technical = new TechnicalRows(prefix, bit),
        };

    private static Channel SubD(Func<ViewportLines, ViewportLineStyle> held, Func<ViewportLines, ViewportLineStyle, ViewportLines> with,
        Func<DisplayPipelineAttributes, (bool Visible, DisplayPipelineAttributes.SubDEdgeColorUse ColorSource, Color Color, int Darkening,
            DisplayPipelineAttributes.SubDThicknessUse WidthSource, float Pixels, float ObjectScale, bool Pattern)> read,
        Action<DisplayPipelineAttributes, (bool Visible, DisplayPipelineAttributes.SubDEdgeColorUse ColorSource, Color Color, int Darkening,
            DisplayPipelineAttributes.SubDThicknessUse WidthSource, float Pixels, float ObjectScale, bool Pattern)> write)
        => new(held, with,
            attributes => read(attributes) switch {
                var found => new() {
                    Visible = found.Visible, Color = found.Color, Darkening = found.Darkening, Pixels = found.Pixels, ObjectScale = found.ObjectScale, ApplyPattern = found.Pattern,
                    ColorSource = found.ColorSource is DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll ? ViewportLineSource.Fixed : ViewportLineSource.Object,
                    WidthSource = found.WidthSource is DisplayPipelineAttributes.SubDThicknessUse.Pixels ? ViewportLineSource.Fixed : ViewportLineSource.Object,
                },
            },
            (attributes, line) => Conversions.Present(line != s_empty, read(attributes)).Iter(found => write(attributes, (
                line.Visible.IfNone(found.Visible),
                line.ColorSource.Map(static source => source is ViewportLineSource.Fixed
                    ? DisplayPipelineAttributes.SubDEdgeColorUse.SingleColorForAll : DisplayPipelineAttributes.SubDEdgeColorUse.ObjectColor).IfNone(found.ColorSource),
                line.Color.IfNone(found.Color), line.Darkening.IfNone(found.Darkening),
                line.WidthSource.Map(static source => source is ViewportLineSource.Fixed
                    ? DisplayPipelineAttributes.SubDThicknessUse.Pixels : DisplayPipelineAttributes.SubDThicknessUse.ObjectWidth).IfNone(found.WidthSource),
                line.Pixels.IfNone(found.Pixels), line.ObjectScale.IfNone(found.ObjectScale), line.ApplyPattern.IfNone(found.Pattern))))) {
            Colors = [ViewportLineSource.Object], Widths = [ViewportLineSource.Object], Darkens = true, Patterned = true,
        };

    private static int PixelCount(float width) => width > 0f ? int.Max(1, int.CreateSaturating(float.Round(width, MidpointRounding.AwayFromZero))) : 0;

    // --- [OPERATIONS]

    public ViewportLines Each(Func<ViewportLineStyle, ViewportLineStyle> change)
        => s_channels.Fold(this, (lines, channel) => channel.Held(lines) switch {
            var line when line == s_empty => lines,
            var line => channel.With(lines, change(line)),
        });

    internal static ViewportLines Read(DisplayPipelineAttributes attributes, ModeTable rows)
        => s_channels.Fold(new ViewportLines(), (lines, channel) => channel.With(lines,
            channel.Technical.Match(Some: technical => technical.Read(channel.Read(attributes), rows), None: () => channel.Read(attributes))));

    internal Fin<Unit> Apply(DisplayPipelineAttributes attributes) => s_channels.TraverseM(channel => channel.Apply(this, attributes)).As().Map(static _ => unit);

    internal HashMap<ModeKey, ModeValue> Rows()
        => s_channels.Choose(channel => channel.Technical.Map(technical => technical.Write(channel.Held(this)))).Flatten()
            .Fold(HashMap<ModeKey, ModeValue>(), static (rows, row) => rows.AddOrUpdate(row.Key, row.Value.Over(rows.Find(row.Key))));
}

public sealed record ViewportIsocurves {
    public Option<bool> Visible { get; init; }
    public Option<bool> Planar { get; init; }
    public Option<DisplayPipelineAttributes.SurfaceIsoColorUse> ColorSource { get; init; }
    public Option<Color> Color { get; init => field = value.Unnamed(); }
    public Option<Color> ColorU { get; init => field = value.Unnamed(); }
    public Option<Color> ColorV { get; init => field = value.Unnamed(); }
    public Option<DisplayPipelineAttributes.SurfaceIsoThicknessUse> WidthSource { get; init; }
    public Option<int> Pixels { get; init; }
    public Option<int> PixelsU { get; init; }
    public Option<int> PixelsV { get; init; }
    public Option<float> ScaleU { get; init; }
    public Option<float> ScaleV { get; init; }
    public Option<float> ScaleW { get; init; }
    public Option<bool> PatternU { get; init; }
    public Option<bool> PatternV { get; init; }
    public Option<bool> PatternW { get; init; }

    internal static ViewportIsocurves Read(DisplayPipelineAttributes attributes) {
        attributes.GetSurfaceIsoApplyPattern(out bool u, out bool v, out bool w);
        return new() {
            Visible = attributes.ShowIsoCurves, Planar = attributes.SurfaceIsoShowForFlatFaces,
            ColorSource = attributes.GetSurfaceIsoColorUsage(), Color = attributes.SurfaceIsoUVColor,
            ColorU = attributes.SurfaceIsoUColor, ColorV = attributes.SurfaceIsoVColor,
            WidthSource = attributes.GetSurfaceIsoThicknessUsage(), Pixels = attributes.SurfaceIsoThickness,
            PixelsU = attributes.SurfaceIsoUThickness, PixelsV = attributes.SurfaceIsoVThickness, ScaleU = attributes.SurfaceIsoThicknessUScale,
            ScaleV = attributes.SurfaceIsoThicknessVScale, ScaleW = attributes.SurfaceIsoThicknessWScale, PatternU = u, PatternV = v, PatternW = w,
        };
    }

    internal ViewportIsocurves Implied()
        => this with {
            ColorSource = ColorSource || (ColorU || ColorV).Map(static _ => DisplayPipelineAttributes.SurfaceIsoColorUse.SpecifiedUV)
                || Color.Map(static _ => DisplayPipelineAttributes.SurfaceIsoColorUse.SingleColorForAll),
            WidthSource = WidthSource || (PixelsU || PixelsV).Map(static _ => DisplayPipelineAttributes.SurfaceIsoThicknessUse.PixelsUV)
                || Pixels.Map(static _ => DisplayPipelineAttributes.SurfaceIsoThicknessUse.SingleWidthForAllCurves)
                || (ScaleU || ScaleV || ScaleW).Map(static _ => DisplayPipelineAttributes.SurfaceIsoThicknessUse.ObjectWidth),
        };

    internal void Apply(DisplayPipelineAttributes attributes) {
        Visible.Iter(value => attributes.ShowIsoCurves = value);
        Planar.Iter(value => attributes.SurfaceIsoShowForFlatFaces = value);
        ColorSource.Iter(attributes.SetSurfaceIsoColorUsage);
        Color.Iter(value => attributes.SurfaceIsoUVColor = value);
        ColorU.Iter(value => attributes.SurfaceIsoUColor = value);
        ColorV.Iter(value => attributes.SurfaceIsoVColor = value);
        WidthSource.Iter(attributes.SetSurfaceIsoThicknessUsage);
        Pixels.Iter(value => attributes.SurfaceIsoThickness = value);
        PixelsU.Iter(value => attributes.SurfaceIsoUThickness = value);
        PixelsV.Iter(value => attributes.SurfaceIsoVThickness = value);
        ScaleU.Iter(value => attributes.SurfaceIsoThicknessUScale = value);
        ScaleV.Iter(value => attributes.SurfaceIsoThicknessVScale = value);
        ScaleW.Iter(value => attributes.SurfaceIsoThicknessWScale = value);
        attributes.GetSurfaceIsoApplyPattern(out bool u, out bool v, out bool w);
        attributes.SetSurfaceIsoApplyPattern(PatternU.IfNone(u), PatternV.IfNone(v), PatternW.IfNone(w));
    }
}
