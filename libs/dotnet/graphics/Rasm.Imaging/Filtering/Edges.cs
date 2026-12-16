using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Processing;
using SixLabors.ImageSharp.Processing.Processors.Convolution;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

public closed record EdgeSource {
    public sealed record Color : EdgeSource;
    public sealed record Hue : EdgeSource;
    public sealed record Saturation : EdgeSource;
    public sealed record Value : EdgeSource;
    public sealed record Alpha : EdgeSource;
    public sealed record Luma(Gamut Working) : EdgeSource;
}

public closed record ContourMarks {
    public sealed record Identity : ContourMarks;
    public sealed record Silhouette(Projection Lens, double Step) : ContourMarks;
    public sealed record Crease(double Angle) : ContourMarks;
}

public sealed record ContourWidth(VaryingNumber Pixels, Option<(double Meters, Camera Camera)> World, Option<(double Near, PixelPass Taper)> Taper) {
    public static Fin<ContourWidth> Of(VaryingNumber pixels, Option<double> world, Option<Camera> camera, Option<(double Near, PixelPass Taper)> taper)
        => (pixels.Value, world.IfNone(1d)) switch {
            (_, var meters) when pixels.Value is not (>= 0f and < float.PositiveInfinity) || pixels.Least is not (>= 0f and < float.PositiveInfinity)
                || meters is not (>= 0d and < double.PositiveInfinity) || taper.Exists(static held => held.Near is not (>= 0d and < double.PositiveInfinity))
                => Fault.Of(ImagingReason.Range, (pixels, world, taper)),
            (0f, _) or (_, 0d) => new ContourWidth(new VaryingNumber(0f), None, None),
            _ => world.Traverse(meters => camera.Map(view => (Meters: meters, Camera: view)).ToFin(Fault.Of(ImagingReason.Missing, camera))).As()
                .Map(placed => new ContourWidth(pixels, placed, taper)),
        };
}

public sealed record ContourLine(Seq<(ContourMarks Marks, PixelPass Guide)> Sources, float Alignment, ContourWidth Width, SignalLight Color) {
    public float Wobble { get; init; }
    public float Breaks { get; init; }
    public float Spacing { get; init; }
    public int Seed { get; init; }
}

[SmartEnum<string>]
public sealed partial class EdgeOperator {

    // --- [OPERATORS]

    public static readonly EdgeOperator Canny = new("canny", [], strongest: false, 1f);
    public static readonly EdgeOperator Sobel = new("sobel", KnownEdgeDetectorKernels.Sobel);
    public static readonly EdgeOperator Scharr = new("scharr", KnownEdgeDetectorKernels.Scharr);
    public static readonly EdgeOperator Prewitt = new("prewitt", KnownEdgeDetectorKernels.Prewitt);
    public static readonly EdgeOperator RobertsCross = new("roberts-cross", KnownEdgeDetectorKernels.RobertsCross);
    public static readonly EdgeOperator Kayyali = new("kayyali", KnownEdgeDetectorKernels.Kayyali);
    public static readonly EdgeOperator Kirsch = new("kirsch", KnownEdgeDetectorKernels.Kirsch);
    public static readonly EdgeOperator Robinson = new("robinson", KnownEdgeDetectorKernels.Robinson);
    public static readonly EdgeOperator Laplacian3 = new("laplacian-3", KnownEdgeDetectorKernels.Laplacian3x3);
    public static readonly EdgeOperator Laplacian5 = new("laplacian-5", KnownEdgeDetectorKernels.Laplacian5x5);
    public static readonly EdgeOperator LaplacianOfGaussian = new("laplacian-of-gaussian", KnownEdgeDetectorKernels.LaplacianOfGaussian);
    public static readonly EdgeOperator Emboss = new("emboss",
        Sobel.Kernels.Tail.Map(static slope => slope with { Weights = slope.Weights.SetItem(slope.Weights.Length / 2, 1f) }).Strict(), strongest: true);

    // --- [KERNELS]

    private EdgeOperator(string key, EdgeDetectorKernel kernel) : this(key, [kernel.KernelXY], strongest: false) { }

    private EdgeOperator(string key, EdgeDetector2DKernel kernel) : this(key, [kernel.KernelX, kernel.KernelY], strongest: false) { }

    private EdgeOperator(string key, EdgeDetectorCompassKernel kernel)
        : this(key, [kernel.North, kernel.NorthWest, kernel.West, kernel.SouthWest, kernel.South, kernel.SouthEast, kernel.East, kernel.NorthEast], strongest: true) { }

    private EdgeOperator(string key, Seq<DenseMatrix<float>> kernels, bool strongest)
        : this(key, kernels.Map(static kernel => new ImageFilter.Convolution(kernel.Columns, kernel.Rows, [.. kernel.Span], WrapMode.Clamp)).Strict(), strongest) { }

    private EdgeOperator(string key, Seq<ImageFilter.Convolution> kernels, bool strongest)
        : this(key, kernels, strongest, 1f / kernels.Map(static kernel => kernel.Weights.Sum(static weight => float.Max(weight, 0f))).Max(0f)) { }

    public Seq<ImageFilter.Convolution> Kernels { get; }
    public bool Strongest { get; }
    public float Gain { get; }

    // --- [DETECTION]

    private static readonly ColorTransform s_hueMagnitude = ColorTransform.Of([
        new ColorTransform.Exponent(ExponentStyle.BasicFwd, new Vector3(2f), Vector3.Zero),
        new ColorTransform.Affine(Matrix4x4.Create(new Vector4(Vector3.One, 0f), new Vector4(Vector3.One, 0f), Vector4.Zero, Vector4.UnitW)),
        new ColorTransform.Exponent(ExponentStyle.BasicRev, new Vector3(2f), Vector3.Zero),
    ]);

    public PixelPass Detected(PixelPass input, EdgeSource source, double sigma, ImageFilter.Canny? canny = null) {
        PixelPass plane = new PixelPass.Positional(new PixelPass.Positional(input, new PositionalOperation.Unpremultiply()), new PositionalOperation.EdgeSource(source)).Opaque;
        return this == Canny
            ? new PixelPass.Filtered(plane, canny ?? new ImageFilter.Canny(Sigma: Some((float)sigma)))
            : Convolved(plane);

        PixelPass Convolved(PixelPass pixels) {
            PixelPass field = sigma > 0d ? new PixelPass.Filtered(pixels, new ImageFilter.Gaussian(sigma, WrapMode.Clamp)) : pixels;
            PixelPass response = new PixelPass.Filtered(field, new ImageFilter.EdgeResponse(this));
            return source is EdgeSource.Hue ? new PixelPass.Point(response, s_hueMagnitude) : response;
        }
    }
}
