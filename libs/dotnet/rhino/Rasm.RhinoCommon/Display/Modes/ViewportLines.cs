using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.Editing;
using Rasm.Editing.Properties;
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
    private static readonly ViewportLineStyle s_empty = new();

    private static readonly Seq<Property<ViewportLines, ViewportLineStyle>> s_lines = StateShape.Of<ViewportLines>() is StateShape.Record { Members: var members }
        ? members.Map(static member => Property.Of<ViewportLines, ViewportLineStyle>(member.Key)).Strict() : [];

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

    internal static Seq<Key> Members => s_lines.Map(static line => line.Key);

    internal Option<Color> Ink => s_lines.Choose(line => line.Read(this)).Filter(static line => line is { IsHidden: false, IsFixed: true }).Choose(static line => line.Color).Head;

    public ViewportLines Each(Func<ViewportLineStyle, ViewportLineStyle> change)
        => s_lines.Fold(this, (lines, line) => line.Read(lines).Filter(static held => held != s_empty).Map(held => line.Written(lines, change(held)).ThrowIfFail()).IfNone(lines));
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

    internal ViewportIsocurves Implied()
        => this with {
            ColorSource = ColorSource || (ColorU || ColorV).Map(static _ => DisplayPipelineAttributes.SurfaceIsoColorUse.SpecifiedUV)
                || Color.Map(static _ => DisplayPipelineAttributes.SurfaceIsoColorUse.SingleColorForAll),
            WidthSource = WidthSource || (PixelsU || PixelsV).Map(static _ => DisplayPipelineAttributes.SurfaceIsoThicknessUse.PixelsUV)
                || Pixels.Map(static _ => DisplayPipelineAttributes.SurfaceIsoThicknessUse.SingleWidthForAllCurves)
                || (ScaleU || ScaleV || ScaleW).Map(static _ => DisplayPipelineAttributes.SurfaceIsoThicknessUse.ObjectWidth),
        };
}

public sealed record ViewportSubDReflection {
    public Option<bool> Visible { get; init; }
    public Option<DisplayPipelineAttributes.SubDReflectionPlaneColorUse> ColorSource { get; init; }
    public Option<Color> Color { get; init => field = value.Unnamed(); }
    [Range(0, 100)] public Option<int> Darkening { get; init; }
    public Option<bool> DrawAxis { get; init; }
    public Option<Color> AxisColor { get; init => field = value.Unnamed(); }
    public Option<float> AxisPixels { get; init; }

    internal ViewportSubDReflection Implied()
        => this with {
            ColorSource = ColorSource || Color.Map(static _ => DisplayPipelineAttributes.SubDReflectionPlaneColorUse.CustomColor),
            DrawAxis = DrawAxis || AxisColor.Map(static _ => true),
        };
}
