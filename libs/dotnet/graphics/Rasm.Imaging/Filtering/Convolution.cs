using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ImageFilter {
    public sealed record Gaussian(double Sigma, WrapMode Border) : ImageFilter;
    public sealed record Separable(ImmutableArray<double> Row, ImmutableArray<double> Column, WrapMode Border) : ImageFilter;
    public sealed record Convolution(int Width, int Height, ImmutableArray<float> Weights, WrapMode Border) : ImageFilter;
    public sealed record Box(int Width, int Height) : ImageFilter;
    public sealed record Integral(bool Squares) : ImageFilter;
    public sealed record Laplacian : ImageFilter;
    public sealed record Dilate(int Width, int Height, ImmutableArray<float> Probe) : ImageFilter;
    public sealed record Scale(PixelExtent Extent, Sampling Sampling) : ImageFilter;
    public sealed record Transpose : ImageFilter;
    public sealed record CumulativeSum(int Axis, bool Exclusive) : ImageFilter;
    public sealed record RowMinimum : ImageFilter;
    public sealed record NormalScores : ImageFilter;
    public sealed record Bloom(int Levels) : ImageFilter;
    public sealed record Ghosts(float Sigma, int Iterations, float Modulation) : ImageFilter;
    public sealed record BokehGather(Iris Iris, double Fringe, PixelPass Radius, double Smoothing, double Cap) : ImageFilter;
    public sealed record LocalTone(float Highlights, float Shadows, float Detail, double Cell, double Surround, Gamut Working) : ImageFilter;
    public sealed record KuwaharaQuadrants(double Radius) : ImageFilter;
    public sealed record KuwaharaSectors(double Radius, double Uniformity, float Sharpness, float Eccentricity) : ImageFilter;
    public sealed record EdgeResponse(EdgeOperator Operator) : ImageFilter;
    public sealed record Lines(float Threshold, float Width, SignalLight Line, SignalLight Under, float Floor) : ImageFilter;
    public sealed record Outlines(PixelPass Depth, Seq<ContourLine> Strokes, Option<SignalLight> Paper, BlendingMode Mode) : ImageFilter;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PointSpread {

    // --- [CONVOLUTION]

    public Fin<PixelPass> Convolved(PixelPass light, PixelExtent frame, WrapMode border)
        => Switch(frame,
                veiling: static (extent, _) => Support(extent),
                diffraction: static (extent, _) => Support(extent),
                bokeh: static (_, bokeh) => Gaussian.Taps(float.Max(float.Max(bokeh.Radii.X, bokeh.Radii.Y), float.Max(bokeh.Radii.Z, bokeh.Radii.W)) * bokeh.Iris.Reach)
                    .Bind(static side => PixelExtent.Validated(side, side)))
            .Map(PixelPass (spread) => new PixelPass.Convolved(light, new PixelPass.Generated(spread, new ProceduralField.Spread(this)), border));

    private static Fin<PixelExtent> Support(PixelExtent frame) => PixelExtent.Validated((2 * frame.Width) - 1, (2 * frame.Height) - 1);

    // --- [CASES]

    public sealed record Veiling(double DegreesPerPixel) : PointSpread;
    public sealed record Diffraction(Iris Pupil, double Airy, Gamut Working) : PointSpread;
    public sealed record Bokeh(Iris Iris, double Fringe, Vector4 Radii) : PointSpread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Gaussian {
    public static Fin<int> Taps(double radius)
        => Fault.Unless(radius >= 0d && radius <= (System.Array.MaxLength - 1) / 2, ImagingReason.Range, radius).Map(_ => (2 * (int)double.Ceiling(radius)) + 1);

    public static Fin<ImmutableArray<double>> Kernel(double sigma, double norm = 1d)
        => Taps(4d * sigma).Map(taps => sigma > 0d ? Normalized(Window.Gauss(taps, 2d * sigma / (taps - 1)), norm) : [1d]);

    private static ImmutableArray<double> Normalized(double[] weights, double norm) {
        TensorPrimitives.Divide(weights, MathNet.Numerics.LinearAlgebra.Vector<double>.Build.Dense(weights).Norm(norm), weights);
        return ImmutableCollectionsMarshal.AsImmutableArray(weights);
    }
}

public static class Glare {
    public static Fin<Option<PixelPass>> Spread(PixelPass input, float threshold, float knee, Func<PixelPass, Fin<PixelPass>> spread, BlendingMode mode, float weight, Seq<Mask> masks)
        => spread(new PixelPass.Positional(input, new PositionalOperation.BrightPass(threshold, knee)))
            .Map(light => mode.Mixed(input, BlendingMode.Normal.Composite(input, light.WithAlpha(input).Straight, 1f, [], AlphaComposition.SrcAtop), weight, masks));

    public static PixelPass Dirt(PixelPass light, PixelPass texture, float gain)
        => BlendingMode.Multiply.Composite(light.Opaque, new PixelPass.Point(texture.Opaque, new ColorTransform.Affine(Matrix4x4.CreateScale(gain) with { Translation = Vector3.One })), 1f, []);
}
