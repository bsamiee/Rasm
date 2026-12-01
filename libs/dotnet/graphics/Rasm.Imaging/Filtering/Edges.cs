using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;
using SixLabors.ImageSharp.Processing.Processors.Convolution;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record EdgeSource {
    public sealed record Color : EdgeSource;
    public sealed record Hue : EdgeSource;
    public sealed record Saturation : EdgeSource;
    public sealed record Value : EdgeSource;
    public sealed record Alpha : EdgeSource;
    public sealed record Luma(Gamut Working) : EdgeSource;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ContourMarks {
    public sealed record Identity : ContourMarks;
    public sealed record Silhouette(Projection Lens, double Step) : ContourMarks;
    public sealed record Crease(double Angle) : ContourMarks;
}

public sealed record ContourWidth(double Pixels, Option<(double Meters, Camera Camera)> World, Option<(double Near, PixelPass Taper)> Taper) {
    public Seq<PixelPass> Inputs => Taper.Map(static taper => taper.Taper).ToSeq();

    public static Fin<ContourWidth> Of(double pixels, Option<double> world, Option<Camera> camera, Option<(double Near, PixelPass Taper)> taper) =>
        pixels is 0d || world.Exists(static meters => meters is 0d)
            ? new ContourWidth(0d, None, taper)
            : world.Traverse(meters => camera.Map(view => (Meters: meters, Camera: view)).ToFin(Fault.Of(ImagingReason.Missing, camera))).As()
                .Map(placed => new ContourWidth(pixels, placed, taper));
}

public sealed record ContourLine(Seq<(ContourMarks Marks, PixelPass Guide)> Sources, float Alignment, ContourWidth Width, SignalLight Color) {
    public Seq<PixelPass> Inputs => Sources.Map(static source => source.Guide) + Width.Inputs;
}

[SmartEnum<string>]
public sealed partial class EdgeOperator {
    public static readonly EdgeOperator Sobel = new("sobel", Taps([KnownEdgeDetectorKernels.Sobel.KernelX, KnownEdgeDetectorKernels.Sobel.KernelY]), strongest: false);
    public static readonly EdgeOperator Scharr = new("scharr", Taps([KnownEdgeDetectorKernels.Scharr.KernelX, KnownEdgeDetectorKernels.Scharr.KernelY]), strongest: false);
    public static readonly EdgeOperator Prewitt = new("prewitt", Taps([KnownEdgeDetectorKernels.Prewitt.KernelX, KnownEdgeDetectorKernels.Prewitt.KernelY]), strongest: false);
    public static readonly EdgeOperator RobertsCross = new("roberts-cross", Taps([KnownEdgeDetectorKernels.RobertsCross.KernelX, KnownEdgeDetectorKernels.RobertsCross.KernelY]), strongest: false);
    public static readonly EdgeOperator Kayyali = new("kayyali", Taps([KnownEdgeDetectorKernels.Kayyali.KernelX, KnownEdgeDetectorKernels.Kayyali.KernelY]), strongest: false);
    public static readonly EdgeOperator Kirsch = new("kirsch", Taps(Compass(KnownEdgeDetectorKernels.Kirsch)), strongest: true);
    public static readonly EdgeOperator Robinson = new("robinson", Taps(Compass(KnownEdgeDetectorKernels.Robinson)), strongest: true);
    public static readonly EdgeOperator Laplacian3 = new("laplacian-3", Taps([KnownEdgeDetectorKernels.Laplacian3x3.KernelXY]), strongest: false);
    public static readonly EdgeOperator Laplacian5 = new("laplacian-5", Taps([KnownEdgeDetectorKernels.Laplacian5x5.KernelXY]), strongest: false);
    public static readonly EdgeOperator LaplacianOfGaussian = new("laplacian-of-gaussian", Taps([KnownEdgeDetectorKernels.LaplacianOfGaussian.KernelXY]), strongest: false);
    public static readonly EdgeOperator Emboss = new("emboss", Taps([Relief(KnownEdgeDetectorKernels.Sobel.KernelY)]), strongest: true);

    public Seq<ImageFilter.Convolution> Kernels { get; }
    public bool Strongest { get; }

    public float Gain => 1f / Kernels.Fold(0f, static (gain, kernel) => float.Max(gain, kernel.Weights.Sum(static weight => float.Max(weight, 0f))));

    private static readonly ColorTransform HueLength = ColorTransform.Of([
        new ColorTransform.Exponent(ExponentStyle.BasicFwd, new Vector3(2f), Vector3.Zero),
        new ColorTransform.Affine(new Matrix4x4(1f, 1f, 1f, 0f, 1f, 1f, 1f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 1f)),
        new ColorTransform.Exponent(ExponentStyle.BasicRev, new Vector3(2f), Vector3.Zero),
    ]);

    public PixelPass Detected(PixelPass input, EdgeSource source, double sigma) {
        PixelPass plane = new PixelPass.Positional(new PixelPass.Positional(input, new PositionalOperation.Unpremultiply()), new PositionalOperation.EdgeSource(source)).Opaque;
        PixelPass response = new PixelPass.Filtered(sigma > 0d ? new PixelPass.Filtered(plane, new ImageFilter.Gaussian(sigma, WrapMode.Clamp)) : plane, new ImageFilter.EdgeResponse(this));
        return source.Switch<PixelPass, PixelPass>(response,
            color: static (edges, _) => edges,
            hue: static (edges, _) => new PixelPass.Point(edges, HueLength),
            saturation: static (edges, _) => edges,
            value: static (edges, _) => edges,
            alpha: static (edges, _) => edges,
            luma: static (edges, _) => edges);
    }

    private static Seq<ImageFilter.Convolution> Taps(Seq<DenseMatrix<float>> kernels) =>
        kernels.Map(static kernel => new ImageFilter.Convolution(kernel.Columns, kernel.Rows, [.. kernel.Span], WrapMode.Clamp));

    private static Seq<DenseMatrix<float>> Compass(EdgeDetectorCompassKernel kernel) =>
        [kernel.North, kernel.NorthWest, kernel.West, kernel.SouthWest, kernel.South, kernel.SouthEast, kernel.East, kernel.NorthEast];

    private static DenseMatrix<float> Relief(DenseMatrix<float> gradient) {
        DenseMatrix<float> kernel = new(gradient.Columns, gradient.Rows, gradient.Span);
        kernel[gradient.Rows / 2, gradient.Columns / 2]++;
        return kernel;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Contours {
    public static PixelPass Magnitudes(PixelPass input, PixelPass edges) => BlendingMode.Normal.Composite(input, edges, 1f, [], PixelAlphaCompositionMode.SrcAtop);

    public static PixelPass Lines(PixelPass input, PixelPass edges, float threshold, float width, SignalLight line, SignalLight under, float floor, BlendingMode mode) =>
        mode.Composite(input, new PixelPass.Filtered(edges, new ImageFilter.Lines(threshold, width, line, under, floor)), 1f, []);
}
