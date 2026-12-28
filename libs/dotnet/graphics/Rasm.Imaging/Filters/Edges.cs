using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Processing;
using SixLabors.ImageSharp.Processing.Processors.Convolution;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class EdgeChannel {
    public static readonly EdgeChannel Luma = new("luma", PixelMeasure.Light);
    public static readonly EdgeChannel Color = new("color", PixelMeasure.Power);
    public static readonly EdgeChannel Hue = new("hue", PixelMeasure.Hue);
    public static readonly EdgeChannel Saturation = new("saturation", PixelMeasure.Saturation);
    public static readonly EdgeChannel Value = new("value", PixelMeasure.Peak);
    public static readonly EdgeChannel Alpha = new("alpha", PixelMeasure.Coverage);

    public PixelMeasure Measure { get; }
}

[Description("What a line follows in a picture of its own")]
public closed record ContourMarks {
    [Description("The picture is the line itself, wherever any of its colors lies above the level")]
    public sealed record Mask(float Level) : ContourMarks;
    [Description("The picture holds a number for each thing in red, whole or as a fraction, and the line runs where it changes")]
    public sealed record Identity : ContourMarks;
    [Description("The picture holds normals, and the line runs where they turn by more than the angle")]
    public sealed record Crease(UnitsNet.Angle Turn) : ContourMarks;
    [Description("The picture holds meters in red, and the line runs where a surface ends in front of another: where the depth bends by more than this share of itself")]
    public sealed record Silhouette(float Bend) : ContourMarks;
}

[Description("One line of a drawing along every mark it follows. It keeps what it marks from the lines after it, and lies over them")]
public sealed record ContourLine(
    [property: Description("Linear light")] Vector4 Color,
    [property: Description("Pixels across, and the most a width in the scene takes")] VaryingNumber Width,
    params Seq<(ContourMarks Marks, Picture Guide)> Sources) {
    [Description("Width in the scene at the depth of the mark")]
    public Option<UnitsNet.Length> World { get; init; }

    [Description("Further shares of the width, each whole where its picture is 1, as the strength of an edge or the pressure of a hand")]
    public Seq<VaryingNumber> Shares { get; init; }

    [Description("Share of the width by the depth of the mark, nearest first. It stays as it is before the first and past the last")]
    public Seq<(UnitsNet.Length Depth, float Share)> Taper { get; init; }

    [Description("Noise the line swells and thins by, and the share of the width it takes. Its lengths count in short sides of the picture")]
    public Option<(NoiseSource Noise, HashSeed Seed, float Share)> Unevenness { get; init; }

    [Description("Side of the edge the line lies on, -1 for the nearer surface, 0 for half on each and 1 for the farther one")]
    public VaryingNumber Alignment { get; init; } = new(0f);

    [Description("Pixels the line strays from its edge")]
    public VaryingNumber Wobble { get; init; } = new(0f);

    [Description("Share of the line left as gaps")]
    public VaryingNumber Breaks { get; init; } = new(0f);

    [Description("Pixels from one stray or gap to the next")]
    public float Spacing { get; init; }

    public uint Seed { get; init; }
}

[Description("Lines along the marks of other pictures, the first over the others. They lie on a paper or on a picture in linear light, as large as the filtered one")]
public sealed record Outlines(params Seq<ContourLine> Lines) : ImageFilter {
    [Description("Meters to what each place shows, in red. It tells the nearer side of an edge from the farther one, and tapers and widths in the scene need it")] public Option<Picture> Depth { get; init; }
    [Description("Lens the depth is seen through. Without one it is seen in perspective, and no width can count in the scene")] public Option<LensProjection> Lens { get; init; }
    [Description("Light under the lines where no picture lies there")] public Vector4 Paper { get; init; }
    [Description("Picture under the lines")] public Option<Picture> Under { get; init; }
    [Description("Share of that picture that stays")][Range(0d, 1d)] public float Kept { get; init; } = 1f;
    [Description("Size of the whole picture and the first pixel of this part in it. The lens is that of the whole")] public Option<(PixelExtent Extent, System.Drawing.Point Origin)> Window { get; init; }
}

[SmartEnum<string>]
public sealed partial class EdgeOperator {
    public static readonly EdgeOperator Canny = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Canny)), [], strongest: false, 1f);
    public static readonly EdgeOperator Sobel = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Sobel)), KnownEdgeDetectorKernels.Sobel);
    public static readonly EdgeOperator Scharr = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Scharr)), KnownEdgeDetectorKernels.Scharr);
    public static readonly EdgeOperator Prewitt = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Prewitt)), KnownEdgeDetectorKernels.Prewitt);
    public static readonly EdgeOperator RobertsCross = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(RobertsCross)), KnownEdgeDetectorKernels.RobertsCross);
    public static readonly EdgeOperator Kayyali = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Kayyali)), KnownEdgeDetectorKernels.Kayyali);
    public static readonly EdgeOperator Kirsch = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Kirsch)), KnownEdgeDetectorKernels.Kirsch);
    public static readonly EdgeOperator Robinson = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Robinson)), KnownEdgeDetectorKernels.Robinson);
    public static readonly EdgeOperator Laplacian3 = new("laplacian-3", KnownEdgeDetectorKernels.Laplacian3x3);
    public static readonly EdgeOperator Laplacian5 = new("laplacian-5", KnownEdgeDetectorKernels.Laplacian5x5);
    public static readonly EdgeOperator LaplacianOfGaussian = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(LaplacianOfGaussian)), KnownEdgeDetectorKernels.LaplacianOfGaussian);
    public static readonly EdgeOperator Emboss = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Emboss)),
        Sobel.Kernels.Tail.Map(static slope => slope with { Weights = slope.Weights.SetItem(slope.Weights.Length / 2, 1f) }).Strict(), strongest: true);

    public Seq<ImageFilter.Correlation> Kernels { get; }
    public bool Strongest { get; }
    public float Gain { get; }

    private static readonly ColorTransform s_hueMagnitude = ColorTransform.Of([
        new ColorTransform.Exponent(ExponentStyle.Basic, new Vector3(2f)),
        new ColorTransform.Affine(Matrix4x4.Create(new Vector4(Vector3.One, 0f), new Vector4(Vector3.One, 0f), Vector4.Zero, Vector4.UnitW)),
        new ColorTransform.Exponent(ExponentStyle.Basic, new Vector3(2f), Inverted: true),
    ]);

    private EdgeOperator(string key, EdgeDetectorKernel kernel) : this(key, [kernel.KernelXY], strongest: false) { }

    private EdgeOperator(string key, EdgeDetector2DKernel kernel) : this(key, [kernel.KernelX, kernel.KernelY], strongest: false) { }

    private EdgeOperator(string key, EdgeDetectorCompassKernel kernel)
        : this(key, [kernel.North, kernel.NorthWest, kernel.West, kernel.SouthWest, kernel.South, kernel.SouthEast, kernel.East, kernel.NorthEast], strongest: true) { }

    private EdgeOperator(string key, Seq<DenseMatrix<float>> kernels, bool strongest)
        : this(key, kernels.Map(static kernel => new ImageFilter.Correlation(kernel.Columns, kernel.Rows, [.. kernel.Span], WrapMode.Clamp)).Strict(), strongest) { }

    private EdgeOperator(string key, Seq<ImageFilter.Correlation> kernels, bool strongest)
        : this(key, kernels, strongest, 1f / kernels.Map(static kernel => kernel.Weights.Sum(static weight => float.Max(weight, 0f))).Max(0f)) { }

    public Picture Detected(Picture input, EdgeChannel channel, Gamut working, double sigma, CannyEdges? canny = null) {
        Picture plane = new Picture.Positional(new Picture.Positional(input, new PositionalOperation.AlphaConversion(AlphaConvention.Straight)), new EdgeSource(channel, working)).Opaque;
        return this == Canny
            ? new Picture.Filtered(plane, canny ?? new CannyEdges(Sigma: Some((float)sigma)))
            : Convolved();

        Picture Convolved() {
            Picture field = sigma > 0d ? new Picture.Filtered(plane, new ImageFilter.Gaussian(sigma, WrapMode.Clamp)) : plane;
            Picture response = new Picture.Filtered(field, new EdgeResponse(this));
            return channel == EdgeChannel.Hue ? new Picture.Transformed(response, s_hueMagnitude) : response;
        }
    }
}

public sealed record EdgeResponse(EdgeOperator Operator) : ImageFilter;

public sealed record CannyEdges(float Low = 0.05f, float High = 0.1f, Option<float> Sigma = default, Option<int> HysteresisPasses = default, bool Perceptual = false) : ImageFilter {
    public const int MostHysteresisPasses = 20;
    public const float GreatestSigma = 16f;
}

public sealed record BrightnessKey : IEffect<BrightnessKey> {
    public static BrightnessKey Default { get; } = new();
    public static BrightnessKey Edges { get; } = new() { Span = Some(ShortSideLength.Create(PixelExtent.Reference.Share(1d))), Threshold = Fraction.Clamped(0.1f) };

    public Fraction Threshold { get; init; } = Fraction.Half;
    public Fraction Softness { get; init; } = Fraction.Clamped(0.05f);
    [Description("Measures the change across this distance instead of the brightness itself")]
    public Option<ShortSideLength> Span { get; init; }
    public bool Inverted { get; init; }
    public bool ShowMatte { get; init; }

    public Option<EffectReach> Reach(EffectContext context)
        => Edge(context).Match(Some: edge => context.Reach(edge), None: static () => Some(new EffectReach(0)));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Picture matte = Edge(context).Match<Picture>(
            Some: edge => new Picture.Filtered(input.Straight, edge),
            None: () => new Picture.Positional(input.Straight, Matte(context)));
        return Some<EffectResult>(ShowMatte ? matte.Opaque : BlendingMode.Normal.Composite(input, matte, 1f, [], AlphaComposition.DestIn));
    }

    private Option<EdgeMatte> Edge(EffectContext context) => Span.Map(width => new EdgeMatte(Matte(context), (float)width.Pixels(context.Canvas)));

    private ThresholdMatte Matte(EffectContext context)
        => new(Inverted ? Vector4.Zero : Vector4.One, Inverted ? Vector4.One : Vector4.Zero, (float)Threshold, (float)Softness, context.Working);
}

public sealed record EdgeMatte(ThresholdMatte Matte, [property: Description("Pixels each way over which the slope of light is measured")] float Reach = 1f) : ImageFilter;

public sealed record ThresholdMatte(Vector4 Foreground, Vector4 Background, float Threshold, float Softness, Gamut Working) : PositionalOperation;

public sealed record EdgeSource(EdgeChannel Channel, Gamut Working) : PositionalOperation;

public sealed record EdgeDetect : IEffect<EdgeDetect> {
    public EdgeOperator Operator { get; init; } = EdgeOperator.Canny;
    public EdgeChannel Source { get; init; } = EdgeChannel.Luma;
    [Description("Lines drawn along the edges, and none shows how strong each edge is")]
    public Option<EdgeLines> Lines { get; init; } = new EdgeLines { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d) };
    public Option<ShortSideLength> Softening { get; init; }
    [Range(0d, 1d)]
    public float LowThreshold { get; init; } = new CannyEdges().Low;
    [Range(0d, 1d)]
    public float HighThreshold { get; init; } = new CannyEdges().High;
    [Range(0, CannyEdges.MostHysteresisPasses)]
    public Option<int> HysteresisPasses { get; init; }
    public bool Perceptual { get; init; }

    public static EdgeDetect Default { get; } = new();

    public EffectNeeds Needs
        => Lines.Bind(static lines => lines.Width).Filter(static width => (float)width.Value > 0f).Map(static width => width.Needs).IfNone(EffectNeeds.None);

    public Option<EffectReach> Reach(EffectContext context) {
        return from reads in context.Reads
               from found in Finding(reads, Operator)
               from steep in Operator == EdgeOperator.Canny && Lines.IsSome ? Finding(reads, EdgeOperator.Sobel) : new EffectReach(0)
               from width in Lines.Bind(static lines => lines.Width).Bind(static width => width.Follows).Match(Some: place => place.Reach(context), None: static () => Some(new EffectReach(0)))
               from tone in Lines.Bind(lines => lines.ToneSoftening || Softening).Match(Some: Softened, None: static () => Some(new EffectReach(0)))
               let across = Lines.Bind(static lines => lines.Width).Map(width => (int)double.Ceiling(width.Value.Pixels(context.Canvas))).IfNone(0)
               select (found | steep | width) + new EffectReach(across + 2) | tone;

        Option<EffectReach> Softened(ShortSideLength sigma) => context.Reach(new ImageFilter.Gaussian(sigma.Pixels(context.Canvas), WrapMode.Mirror));

        Option<EffectReach> Finding(Func<PictureStep, Fin<EffectReach>> reads, EdgeOperator edge)
            => edge == EdgeOperator.Canny ? reads(Tracing(context)).ToOption()
                : from soft in Softening.Match(Some: Softened, None: static () => Some(new EffectReach(0)))
                  from answered in reads(new EdgeResponse(edge)).ToOption()
                  select soft + answered;
    }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Lines.Match<Fin<Option<EffectResult>>>(
            None: () => Some<EffectResult>(input.Recolored(Detected(input, context))),
            Some: lines => lines.Fill.IsNone && lines.Width.ForAll(static width => (float)width.Value is 0f) ? Option<EffectResult>.None :
                from width in lines.Width.Traverse(value => context.Varied(input, value)).As()
                let ink = context.Working.Linear(lines.Line)
                let fill = lines.Fill.Map(context.Working.Linear)
                let edges = Detected(input, context)
                let steepness = Operator == EdgeOperator.Canny ? EdgeOperator.Sobel.Detected(input, Source, context.Working, Softening.Pixels(context.Canvas)) : edges
                let strongest = new Picture.Positional(steepness, new EdgeSource(EdgeChannel.Value, context.Working))
                select Some<EffectResult>(new EffectResult.Layer(context.Encoded(new Picture.Filtered(input, new Outlines(
                    new ContourLine(ink, width.IfNone(static () => new VaryingNumber(0f)), (new ContourMarks.Mask(lines.Threshold), edges)) {
                        Shares = lines.WidthByStrength > 0f ? [new VaryingNumber(1f, 1f - lines.WidthByStrength, Some<Picture>(strongest))] : [],
                    }) { Paper = fill.IfNone(Vector4.Zero), Under = lines.Toned(input, context, fill, ink, Softening), Window = context.Window })))),
            None: () => Some<EffectResult>(input.Recolored(Detected(input, context))));

    private Picture Detected(Picture input, EffectContext context) => Operator.Detected(input, Source, context.Working, Softening.Pixels(context.Canvas), Tracing(context));

    private CannyEdges Tracing(EffectContext context) => new(LowThreshold, HighThreshold, Softening.Map(size => (float)size.Pixels(context.Canvas)), HysteresisPasses, Perceptual);
}

public sealed record InkLines : IEffect<InkLines> {
    public static InkLines Default { get; } = new();
    public static InkLines Brush { get; } = new() { Width = ShortSideLength.Create(PixelExtent.Reference.Share(4d)), Fill = 0.15f };

    public ShortSideLength Width { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1.5d));
    public ShortSideLength Smoothing { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1.5d));
    public float Threshold { get; init; } = 0.025f;
    public Fraction Softness { get; init; } = Fraction.Clamped(0.02f);
    public float Coherence { get; init; } = 1.5f;
    public float Fill { get; init; }
    public Unicolour Ink { get; init; } = new(ColourSpace.Rgb, 0d);
    public Unicolour Paper { get; init; } = new(ColourSpace.Rgb, 1d);

    public bool Idle => (float)Width is 0f;
    public Option<EffectReach> Reach(EffectContext context) => context.Reach(Lines(context));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Some<EffectResult>(context.Encoded(new Picture.Filtered(context.Decoded(input), Lines(context))));

    private CoherentLines Lines(EffectContext context)
        => new((float)Width.Pixels(context.Canvas), Threshold, (float)Softness, Coherence, new Associating().Invoke(context.Working.Linear(Ink)),
            new Associating().Invoke(context.Working.Linear(Paper)), context.Working, Smoothing.Pixels(context.Canvas)) { Fill = Fill };
}

public sealed record CoherentLines(float Width, float Threshold, float Softness, float Coherence, Vector4 Ink, Vector4 Paper, Gamut Working, double Smoothing = 1.5d) : ImageFilter {
    [Description("Light below which the paper fills with ink, 0 for lines alone")][Range(0d, 65504d)] public float Fill { get; init; }
    [Description("Directions the lines join along, as Printing.Form measures them. Those of the picture itself without them")] public Option<Picture> Form { get; init; }
}

public sealed record EdgeLines([property: Usual(0.02d, 0.5d)] float Threshold = 0.1f) {
    public Unicolour Line { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);
    public Option<Unicolour> Fill { get; init; }
    [Description("How far image luminance blends the fill toward the line color")]
    [Range(0d, 1d)]
    public float ToneStrength { get; init; }
    [Description("Gaussian sigma for the fill tone. Leave unset to follow edge softening")]
    public Option<ShortSideLength> ToneSoftening { get; init; }
    [Range(0d, 1d)]
    public float WidthByStrength { get; init; }
    public Option<Varying<ShortSideLength>> Width { get; init; } = Some<Varying<ShortSideLength>>(ShortSideLength.Create(PixelExtent.Reference.Share(1d)));

    internal Option<Picture> Toned(Picture input, EffectContext context, Option<Vector4> fill, Vector4 ink, Option<ShortSideLength> softening)
        => fill.Filter(_ => ToneStrength is not 0f).Map<Picture>(paper => {
            Picture luminance = new Picture.Positional(new Picture.Transformed(input.Straight, context.Signal.Decode),
                new EdgeSource(EdgeChannel.Luma, context.Working));
            Picture bounded = new Picture.Transformed(luminance, new ColorTransform.Range(Some((0f, 0f)), Some((1f, 1f))));
            double sigma = (ToneSoftening || softening).Pixels(context.Canvas);
            Picture field = sigma is 0d ? bounded : new Picture.Filtered(bounded, new ImageFilter.Gaussian(sigma, WrapMode.Mirror));
            Vector3 start = paper.AsVector3();
            Vector3 span = ToneStrength * (ink.AsVector3() - start);
            return new Picture.Transformed(field, new ColorTransform.Affine(Gamut.Columns(rgb => rgb.X * span) with { Translation = start }));
        });
}

public sealed record EdgeAntialias(
    [property: Unit(RatioUnit.DecimalFraction)][property: Range(0f, 1f)] float Threshold = 0.06f,
    [property: Range(1, byte.MaxValue)] int Search = 12) : IEffect<EdgeAntialias> {
    public static EdgeAntialias Default { get; } = new();

    [Description("What antialiasing leaves alone")]
    public Option<Coverage> Protection { get; init; }

    bool IEffect<EdgeAntialias>.Idle => Protection == Some(Coverage.Whole);

    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads
           from place in Protection.Traverse(coverage => coverage.Reach(context)).As()
           from smoothed in reads(Smoothed(new Picture.Frame(), place.Map(static _ => (Picture)new Picture.Frame()), context)).ToOption()
           select smoothed | place.IfNone(new EffectReach(0));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Protection.Traverse(coverage => coverage.Plane(input, context)).As().Map(protection => Some(context.Replacement(Smoothed(input, protection.Flatten(), context))));

    private Antialiasing Smoothed(Picture input, Option<Picture> kept, EffectContext context)
        => new(input, kept, context.Working.Luminance, context.Signal is not Transfer.Linear, Threshold, Search);
}

public sealed record Antialiasing(Picture Picture, Option<Picture> Protection, Vector3 Luminance, bool Encoded, float Threshold, int Search) : PictureGenerator;
