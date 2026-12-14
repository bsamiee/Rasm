using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class EdgeChannel {
    public static readonly EdgeChannel Luma = new("luma", static gamut => new EdgeSource.Luma(gamut));
    public static readonly EdgeChannel Color = new("color", static _ => new EdgeSource.Color());
    public static readonly EdgeChannel Hue = new("hue", static _ => new EdgeSource.Hue());
    public static readonly EdgeChannel Saturation = new("saturation", static _ => new EdgeSource.Saturation());
    public static readonly EdgeChannel Value = new("value", static _ => new EdgeSource.Value());
    public static readonly EdgeChannel Alpha = new("alpha", static _ => new EdgeSource.Alpha());

    [UseDelegateFromConstructor]
    public partial EdgeSource Plane(Gamut gamut);
}

[SmartEnum<string>]
internal sealed partial class EdgeRendering {
    public static readonly EdgeRendering Magnitude = new("magnitude", static (_, _, input, edges) => input.Recolored(edges));
    public static readonly EdgeRendering Lines = new("lines", static (state, context, input, edges) => state.Stroked(context, input, edges, state.Line, 0f));
    public static readonly EdgeRendering LinesOnFill = new("lines-on-fill", static (state, context, input, edges) => state.Stroked(context, input, edges, state.Fill, 1f));

    [UseDelegateFromConstructor]
    public partial PixelPass Render(EdgeDetect state, PassContext context, PixelPass input, PixelPass edges);
}

[SmartEnum<string>]
internal sealed partial class LineClass {
    public static readonly LineClass Outer = new("outer", static outline => outline.Outer, static outline => outline.Alignment);
    public static readonly LineClass Inner = new("inner", static outline => outline.Inner, static _ => 0f);

    [UseDelegateFromConstructor]
    public partial ContourStroke Stroke(GeometryOutline state);

    [UseDelegateFromConstructor]
    public partial float Alignment(GeometryOutline state);
}

[SmartEnum<string>]
internal sealed partial class OutlineSource {
    public static readonly OutlineSource Silhouette = new("silhouette", GuideRole.Depth, static outline => outline.Silhouette,
        static (state, context) => context.Camera.Map(ContourMarks (camera) => new ContourMarks.Silhouette(camera.Lens, state.Step)));
    public static readonly OutlineSource Crease = new("crease", GuideRole.Normal, static outline => outline.Crease,
        static (state, _) => Some<ContourMarks>(new ContourMarks.Crease(state.CreaseAngle.Radians.ToDouble())));
    public static readonly OutlineSource Object = new("object", GuideRole.ObjectId, static outline => outline.Object, static (_, _) => Some<ContourMarks>(new ContourMarks.Identity()));
    public static readonly OutlineSource Material = new("material", GuideRole.MaterialId, static outline => outline.Material, static (_, _) => Some<ContourMarks>(new ContourMarks.Identity()));

    public GuideRole Role { get; }

    [UseDelegateFromConstructor]
    public partial Option<LineClass> Route(GeometryOutline state);

    [UseDelegateFromConstructor]
    public partial Option<ContourMarks> Marks(GeometryOutline state, PassContext context);
}

internal sealed record EdgeDetect(
    EdgeOperator Operator, EdgeChannel Source, EdgeRendering Rendering, float Threshold, Unicolour Line,
    Unicolour Fill, BlendingMode Mode) : IPixelStage<EdgeDetect> {
    public static EdgeDetect Default { get; } = new(
        EdgeOperator.Kirsch, EdgeChannel.Luma, EdgeRendering.LinesOnFill, 0.1f, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), BlendingMode.Normal) {
        Width = ShortSideLength.Create(1f / ReferenceFrame.Height),
    };

    public Option<ShortSideLength> Softening { get; init; }
    public Option<ShortSideLength> Width { get; init; }

    public static Fin<Option<PixelPass>> Pass(EdgeDetect state, PixelPass input, PassContext context)
        => state.Rendering == EdgeRendering.Lines && state.Width.IsNone ? None
            : Some(state.Rendering.Render(state, context, input, state.Operator.Detected(input, state.Source.Plane(context.Working), state.Softening.Pixels(context.Extent))));

    public PixelPass Stroked(PassContext context, PixelPass input, PixelPass edges, Unicolour ground, float floor)
        => Contours.Lines(input, edges, Threshold, (float)Width.Pixels(context.Extent), RampTables.Light(Line, context), RampTables.Light(ground, context), floor, Mode);
}

internal sealed record ContourStroke(ShortSideLength Width, Unicolour Color) {
    public static ContourStroke Default { get; } = new(ShortSideLength.Create(3f / ReferenceFrame.Height), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d));

    public Option<UnitsNet.Length> World { get; init; }

    public Fin<ContourLine> Line(Seq<(ContourMarks Marks, PixelPass Guide)> sources, float alignment, PassContext context, Option<(double Near, PixelPass Taper)> taper)
        => ContourWidth.Of(Width.Pixels(context.Extent), World.Map(static world => world.Meters.ToDouble()), context.Camera, taper)
            .Map(width => new ContourLine(sources, alignment, width, RampTables.Light(Color, context)));
}

internal sealed record GeometryOutline(float Step, Angle CreaseAngle, ContourStroke Outer, float Alignment, ContourStroke Inner, Seq<RampStop> TaperRamp, BlendingMode Mode)
    : IPixelStage<GeometryOutline> {
    public static GeometryOutline Default { get; } = new(
        0.05f, Angle.FromDegrees(180d - 134.4d), ContourStroke.Default, 0f, ContourStroke.Default with { Width = ShortSideLength.Create(1.5f / ReferenceFrame.Height) }, Presets.Grayscale,
        BlendingMode.Normal) {
        Silhouette = LineClass.Outer,
        Crease = LineClass.Inner,
        Object = LineClass.Outer,
    };

    public Option<LineClass> Silhouette { get; init; }
    public Option<LineClass> Crease { get; init; }
    public Option<LineClass> Object { get; init; }
    public Option<LineClass> Material { get; init; }
    public Option<UnitsNet.Length> TaperNear { get; init; }

    public Option<Unicolour> Paper { get; init; }

    public static Seq<GuideRole> Guides(GeometryOutline state)
        => GuideRole.Depth.Cons(toSeq(OutlineSource.Items).Filter(source => source.Route(state).IsSome).Map(static source => source.Role)).Distinct();

    public static Fin<Option<PixelPass>> Pass(GeometryOutline state, PixelPass input, PassContext context)
        => (from depth in context.Guide(GuideRole.Depth)
            let sources = toSeq(OutlineSource.Items).Choose(source =>
                from line in source.Route(state)
                from guide in context.Guide(source.Role)
                from marks in source.Marks(state, context)
                select (Line: line, Mark: (marks, guide)))
            where !sources.IsEmpty || state.Paper.IsSome
            select (Depth: depth, Sources: sources))
        .Traverse(drawn =>
            from taper in state.TaperNear.Traverse(near =>
                from ramp in RampTables.Of(state.TaperRamp, context.Working)
                from table in KernelTables.Data(toSeq(ramp.Samples))
                select (near.Meters.ToDouble(), table)).As()
            from lines in toSeq(LineClass.Items)
                .Map(line => (Class: line, Sources: drawn.Sources.Filter(source => source.Line == line).Map(static source => source.Mark)))
                .Filter(static line => !line.Sources.IsEmpty)
                .Traverse(line => line.Class.Stroke(state).Line(line.Sources, line.Class.Alignment(state), context, taper)).As()
            select (PixelPass)new PixelPass.Filtered(input, new ImageFilter.Outlines(drawn.Depth, lines, state.Paper.Map(paper => RampTables.Light(paper, context)), state.Mode))).As();
}
