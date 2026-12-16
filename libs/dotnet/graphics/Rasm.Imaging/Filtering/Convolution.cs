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

public closed record ImageFilter {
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
    public sealed record Outlines(PixelPass Depth, Seq<ContourLine> Strokes, SignalLight Paper) : ImageFilter;
    public sealed record Guided(PixelPass Guide, int Diameter, float Epsilon) : ImageFilter;
}

public closed record PointSpread {

    // --- [CONVOLUTION]

    public Fin<PixelPass> Convolved(PixelPass light, PixelExtent frame, WrapMode border)
        => (this switch {
            Veiling => Support(frame),
            Diffraction => Support(frame),
            Bokeh bokeh => Gaussian.Taps(float.Max(float.Max(bokeh.Radii.X, bokeh.Radii.Y), float.Max(bokeh.Radii.Z, bokeh.Radii.W)) * bokeh.Iris.Reach)
                .Bind(static side => PixelExtent.Validated(side, side)),
        }).Map(PixelPass (spread) => new PixelPass.Convolved(light, new PixelPass.Generated(spread, new ProceduralField.Spread(this)), border));

    private static Fin<PixelExtent> Support(PixelExtent frame) => PixelExtent.Validated(2 * frame.Width - 1, 2 * frame.Height - 1);

    // --- [CASES]

    public sealed record Veiling(double DegreesPerPixel) : PointSpread;
    public sealed record Diffraction(Iris Pupil, double Airy, Gamut Working) : PointSpread;
    public sealed record Bokeh(Iris Iris, double Fringe, Vector4 Radii) : PointSpread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Gaussian {
    public static Fin<int> Taps(double radius)
        => Fault.Unless(radius >= 0d && radius <= (System.Array.MaxLength - 1) / 2, ImagingReason.Range, radius).Map(_ => 2 * (int)double.Ceiling(radius) + 1);

    public static Fin<ImmutableArray<double>> Kernel(double sigma, double norm = 1d)
        => Taps(4d * sigma).Map(taps => sigma > 0d ? Normalized(Window.Gauss(taps, 2d * sigma / (taps - 1)), norm) : [1d]);

    private static ImmutableArray<double> Normalized(double[] weights, double norm) {
        TensorPrimitives.Divide(weights, MathNet.Numerics.LinearAlgebra.Vector<double>.Build.Dense(weights).Norm(norm), weights);
        return ImmutableCollectionsMarshal.AsImmutableArray(weights);
    }
}

public static class Glare {
    public static PixelPass Bright(PixelPass input, float threshold, float knee, Seq<Mask> from) {
        PixelPass light = new PixelPass.Positional(input, new PositionalOperation.BrightPass(threshold, knee));
        return from.IsEmpty ? light : BlendingMode.Normal.Composite(light.Opaque, light.Opaque, 1f, from, AlphaComposition.DestIn).WithAlpha(light);
    }

    public static PixelPass Spread(PixelPass input, PixelPass light, Seq<Mask> from)
        => from.IsEmpty
            ? BlendingMode.Normal.Composite(input, light.WithAlpha(input).Straight, 1f, [], AlphaComposition.SrcAtop)
            : BlendingMode.Add.Composite(
                BlendingMode.Normal.Composite(input, input.Opaque, 1f, from, AlphaComposition.DestOut).WithAlpha(input), light.WithAlpha(input).Straight, 1f, [], AlphaComposition.SrcAtop);

    public static PixelPass Dirt(PixelPass light, PixelPass texture, float gain)
        => BlendingMode.Multiply.Composite(light.Opaque, new PixelPass.Point(texture.Opaque, new ColorTransform.Affine(Matrix4x4.CreateScale(gain) with { Translation = Vector3.One })), 1f, []);
}

public static class LocalContrast {
    public static PixelPass Sharpened(PixelPass input, float amount, double exposure, Gamut working) {
        Vector4 poles = new(1f, -1f, 0f, 0f);
        PixelPass levels = new PixelPass.Point(input, new ColorTransform.Affine(
            Matrix4x4.Create(working.Luminance.X * poles, working.Luminance.Y * poles, working.Luminance.Z * poles, Vector4.UnitW))).Opaque;
        return new PixelPass.Positional(input, new PositionalOperation.Sharpen(
            new PixelPass.Filtered(input, new ImageFilter.Laplacian()),
            BlendingMode.Subtract.Composite(
                new PixelPass.Filtered(levels, new ImageFilter.Dilate(3, 3, [float.MaxValue, 0f, float.MaxValue, 0f, 0f, 0f, float.MaxValue, 0f, float.MaxValue])), levels, 1f, []),
            amount, float.Exp2((float)exposure)));
    }
}

public static class Kuwahara {
    public static PixelPass Quadrants(PixelPass input, double radius) => input.Recolored(new PixelPass.Filtered(input.Straight, new ImageFilter.KuwaharaQuadrants(radius)));

    public static Fin<PixelPass> Sectors(PixelPass input, double radius, double uniformity, float sharpness, float eccentricity)
        => Gaussian.Taps(radius * double.Max(1d + eccentricity, 1d / (1d + eccentricity)))
            .Map(_ => input.Recolored(new PixelPass.Filtered(input.Straight, new ImageFilter.KuwaharaSectors(radius, uniformity, sharpness, eccentricity))));
}
