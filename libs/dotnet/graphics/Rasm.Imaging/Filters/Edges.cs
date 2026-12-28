using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Processing;
using SixLabors.ImageSharp.Processing.Processors.Convolution;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class EdgeChannel {
    public static readonly EdgeChannel Luma = new("luma", imaging_measure.light);
    public static readonly EdgeChannel Color = new("color", imaging_measure.power);
    public static readonly EdgeChannel Hue = new("hue", imaging_measure.hue);
    public static readonly EdgeChannel Saturation = new("saturation", imaging_measure.saturation);
    public static readonly EdgeChannel Value = new("value", imaging_measure.peak);
    public static readonly EdgeChannel Alpha = new("alpha", imaging_measure.coverage);

    public imaging_measure Measure { get; }
}

public closed record ContourMarks {
    public sealed record Identity : ContourMarks;
    public sealed record Silhouette(Projection Lens, double Step) : ContourMarks;
    public sealed record Crease(double Angle) : ContourMarks;
}

public sealed record ContourWidth(VaryingNumber Pixels, Option<(double Meters, Camera Camera)> World, Option<(double Near, Picture Taper)> Taper) {
    public static Fin<ContourWidth> Of(VaryingNumber pixels, Option<double> world, Option<Camera> camera, Option<(double Near, Picture Taper)> taper)
        => Fault.Unless(
                pixels.Value is >= 0f and < float.PositiveInfinity && pixels.Least is >= 0f and < float.PositiveInfinity
                    && world.ForAll(static meters => meters is >= 0d and < double.PositiveInfinity) && taper.ForAll(static held => held.Near is >= 0d and < double.PositiveInfinity),
                ImagingReason.Range, (pixels, world, taper))
            .Bind(_ => pixels.Value is 0f || world.Exists(static meters => meters is 0d)
                ? new ContourWidth(new VaryingNumber(0f), None, None)
                : world.Traverse(meters => camera.Map(view => (Meters: meters, Camera: view)).ToFin(Fault.Of(ImagingReason.Missing, camera))).As()
                    .Map(placed => new ContourWidth(pixels, placed, taper)));
}

public sealed record ContourLine(
    Seq<(ContourMarks Marks, Picture Guide)> Sources, float Alignment, ContourWidth Width, SignalLight Color,
    float Wobble = 0f, float Breaks = 0f, float Spacing = 0f, int Seed = 0);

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

    public Picture Detected(Picture input, EdgeChannel channel, Gamut working, double sigma, ImageFilter.Canny? canny = null) {
        Picture plane = new Picture.Positional(new Picture.Positional(input, new PositionalOperation.Unpremultiply()), new PositionalOperation.EdgeSource(channel, working)).Opaque;
        return this == Canny
            ? new Picture.Filtered(plane, canny ?? new ImageFilter.Canny(Sigma: Some((float)sigma)))
            : Convolved();

        Picture Convolved() {
            Picture field = sigma > 0d ? new Picture.Filtered(plane, new ImageFilter.Gaussian(sigma, WrapMode.Clamp)) : plane;
            Picture response = new Picture.Filtered(field, new ImageFilter.EdgeResponse(this));
            return channel == EdgeChannel.Hue ? new Picture.Point(response, s_hueMagnitude) : response;
        }
    }
}

public sealed record EdgeDetect : IEffect<EdgeDetect> {
    public EdgeOperator Operator { get; init; } = EdgeOperator.Canny;
    public EdgeChannel Source { get; init; } = EdgeChannel.Luma;
    [Description("Lines drawn along the edges, and none shows how strong each edge is")]
    public Option<EdgeLines> Lines { get; init; } = new EdgeLines { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d) };
    public Option<ShortSideLength> Softening { get; init; }
    [Range(0d, 1d)]
    public float LowThreshold { get; init; } = new ImageFilter.Canny().Low;
    [Range(0d, 1d)]
    public float HighThreshold { get; init; } = new ImageFilter.Canny().High;
    [Range(0, ImageFilter.Canny.MostHysteresisPasses)]
    public Option<int> HysteresisPasses { get; init; }
    public bool Perceptual { get; init; }

    public static EdgeDetect Default { get; } = new();

    public EffectNeeds Needs
        => Lines.Bind(static lines => lines.Width).Filter(static width => (float)width.Value > 0f).Map(static width => width.Needs).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Lines.Match<Fin<Option<EffectResult>>>(
            None: () => Some<EffectResult>(input.Recolored(Detected(input, context))),
            Some: lines => lines.Fill.IsNone && lines.Width.ForAll(static width => (float)width.Value is 0f) ? Option<EffectResult>.None :
                from width in lines.Width.Traverse(value => context.Varied(input, value)).As()
                let ink = context.Encoded(lines.Line)
                let fill = lines.Fill.Map(context.Encoded)
                from tone in lines.Toned(input, context, fill, ink, Softening)
                let strength = Operator == EdgeOperator.Canny && lines.WidthByStrength > 0f
                    ? Some(EdgeOperator.Sobel.Detected(input, Source, context.Working, Softening.Pixels(context.Canvas)))
                    : None
                select Some<EffectResult>(new EffectResult.Layer(new Picture.Filtered(
                    Detected(input, context),
                    new ImageFilter.Lines(lines.Threshold, width.IfNone(static () => new VaryingNumber(0f)), ink, fill.IfNone(ink),
                        fill.IsSome ? 1f : 0f, lines.WidthByStrength, strength) { Underlay = tone }))));

    private Picture Detected(Picture input, EffectContext context)
        => Operator.Detected(input, Source, context.Working, Softening.Pixels(context.Canvas),
            new ImageFilter.Canny(LowThreshold, HighThreshold, Softening.Map(size => (float)size.Pixels(context.Canvas)), HysteresisPasses, Perceptual));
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

    internal Fin<Option<Picture>> Toned(Picture input, EffectContext context, Option<SignalLight> fill, SignalLight ink, Option<ShortSideLength> softening)
        => ToneStrength is 0f || fill.IsNone ? Option<Picture>.None
            : Fault.Unless(ToneStrength is >= 0f and <= 1f, ImagingReason.Range, ToneStrength).Map(_ => fill.Map<Picture>(paper => {
                Picture luminance = new Picture.Positional(new Picture.Point(input.Straight, context.Signal.Decode),
                    new PositionalOperation.EdgeSource(EdgeChannel.Luma, context.Working));
                Picture bounded = new Picture.Point(luminance, new ColorTransform.Range(Some((0f, 0f)), Some((1f, 1f))));
                double sigma = (ToneSoftening || softening).Pixels(context.Canvas);
                Picture field = sigma is 0d ? bounded : new Picture.Filtered(bounded, new ImageFilter.Gaussian(sigma, WrapMode.Mirror));
                Vector3 start = paper.Linear.AsVector3();
                Vector3 span = ToneStrength * (ink.Linear.AsVector3() - start);
                return new Picture.Point(field, ColorTransform.Of([
                    new ColorTransform.Affine(Gamut.Columns(rgb => rgb.X * span) with { Translation = start }), paper.Encoding,
                ]));
            }));
}

public sealed record EdgeAntialias(
    [property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float Threshold = 0.06f,
    [property: Range(1, byte.MaxValue)] int Search = 12) : IEffect<EdgeAntialias> {
    public static EdgeAntialias Default { get; } = new();

    [Description("What antialiasing leaves alone")]
    public Option<Coverage> Protection { get; init; }

    bool IEffect<EdgeAntialias>.Idle => Protection == Some(Coverage.Whole);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from valid in Fault.Unless(Threshold is >= 0f and <= 1f && Search is >= 1 and <= byte.MaxValue, ImagingReason.Range, (Threshold, Search))
           from protection in Protection.Traverse(coverage => coverage.Plane(input, context)).As()
           select Some(context.Replacement(new Finishing.Antialiasing(input, protection.Flatten(), context.Working.Luminance, context.Signal is not Transfer.Linear, Threshold, Search)));
}
