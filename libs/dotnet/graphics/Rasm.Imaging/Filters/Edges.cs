using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Processing;
using SixLabors.ImageSharp.Processing.Processors.Convolution;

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
