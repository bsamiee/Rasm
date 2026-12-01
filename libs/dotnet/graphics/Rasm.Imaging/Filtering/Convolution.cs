using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using MathNet.Numerics.Distributions;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using SixLabors.ImageSharp.PixelFormats;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ImageFilter {

    // --- [EDGES]

    public Seq<PixelPass> Inputs =>
        Switch<Seq<PixelPass>>(
            gaussian: static _ => [],
            separable: static _ => [],
            convolution: static _ => [],
            box: static _ => [],
            integral: static _ => [],
            laplacian: static _ => [],
            dilate: static _ => [],
            scale: static _ => [],
            transpose: static _ => [],
            distanceTransform: static _ => [],
            cumulativeSum: static _ => [],
            normalScores: static _ => [],
            bloom: static _ => [],
            ghosts: static _ => [],
            bokehGather: static gather => [gather.Radius],
            localTone: static _ => [],
            kuwaharaQuadrants: static _ => [],
            kuwaharaSectors: static _ => [],
            edgeResponse: static _ => [],
            lines: static _ => [],
            outlines: static outlines => outlines.Depth.Cons(outlines.Strokes.Bind(static stroke => stroke.Inputs)));

    protected virtual bool PrintMembers(StringBuilder builder) => false;

    // --- [CASES]

    public sealed record Gaussian(double Sigma, WrapMode Border) : ImageFilter;
    public sealed record Separable(ImmutableArray<double> Row, ImmutableArray<double> Column, WrapMode Border) : ImageFilter;
    public sealed record Convolution(int Width, int Height, ImmutableArray<float> Weights, WrapMode Border) : ImageFilter;
    public sealed record Box(int Width, int Height) : ImageFilter;
    public sealed record Integral(bool Squares) : ImageFilter;
    public sealed record Laplacian : ImageFilter;
    public sealed record Dilate(int Width, int Height, ImmutableArray<float> Probe) : ImageFilter;
    public sealed record Scale(PixelExtent Extent, Sampling Sampling) : ImageFilter;
    public sealed record Transpose : ImageFilter;
    public sealed record DistanceTransform : ImageFilter;
    public sealed record CumulativeSum(int Axis, bool Exclusive) : ImageFilter;
    public sealed record NormalScores : ImageFilter;
    public sealed record Bloom(int Levels) : ImageFilter;
    public sealed record Ghosts(float Sigma, int Iterations, float Modulation) : ImageFilter;
    public sealed record BokehGather(Iris Iris, double Fringe, PixelPass Radius, double Smoothing) : ImageFilter;
    public sealed record LocalTone(float Highlights, float Shadows, float Detail, double Cell, double Surround, Gamut Working) : ImageFilter;
    public sealed record KuwaharaQuadrants(double Radius) : ImageFilter;
    public sealed record KuwaharaSectors(double Radius, double Uniformity, float Sharpness, float Eccentricity) : ImageFilter;
    public sealed record EdgeResponse(EdgeOperator Operator) : ImageFilter;
    public sealed record Lines(float Threshold, float Width, SignalLight Line, SignalLight Under, float Floor) : ImageFilter;
    public sealed record Outlines(PixelPass Depth, Seq<ContourLine> Strokes, Option<SignalLight> Paper, BlendingMode Mode) : ImageFilter;
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PointSpread {
    public Fin<PixelPass> Convolved(PixelPass light, PixelExtent frame, WrapMode border) =>
        Switch(frame,
                veiling: static (frame, _) => Spanning(frame),
                diffraction: static (frame, _) => Spanning(frame),
                bokeh: static (_, bokeh) => Gaussian.Taps(float.Max(float.Max(bokeh.Radii.X, bokeh.Radii.Y), float.Max(bokeh.Radii.Z, bokeh.Radii.W)) * bokeh.Iris.Circumradius / double.Min(bokeh.Iris.Squeeze, 1d))
                    .Bind(static side => PixelExtent.Validated(side, side)))
            .Map(PixelPass (extent) => new PixelPass.Convolved(light, new PixelPass.Generated(extent, new ProceduralField.Spread(this)), border));

    public sealed record Veiling(double DegreesPerPixel) : PointSpread;
    public sealed record Diffraction(Iris Pupil, double Airy, Gamut Working) : PointSpread;
    public sealed record Bokeh(Iris Iris, double Fringe, Vector4 Radii) : PointSpread;

    private static Fin<PixelExtent> Spanning(PixelExtent frame) => PixelExtent.Validated((2 * frame.Width) - 1, (2 * frame.Height) - 1);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Gaussian {
    public static Fin<int> Taps(double radius) =>
        double.Ceiling(radius) switch {
            var reach when double.IsFinite(reach) && reach >= 0d && (2d * reach) + 1d <= int.MaxValue => (2 * (int)reach) + 1,
            _ => Fault.Of(ImagingReason.Range, radius),
        };

    public static Fin<ImmutableArray<double>> Kernel(double sigma, double norm = 1d) =>
        Taps(3d * sigma).Map(taps => sigma > 0d
            ? ImmutableCollectionsMarshal.AsImmutableArray(MathNet.Numerics.LinearAlgebra.Vector<double>.Build.Dense(taps, tap => Normal.PDF(0d, sigma, tap - (taps / 2))).Normalize(norm).ToArray())
            : [1d]);
}

public static class Glare {
    public static Fin<Option<PixelPass>> Spread(PixelPass input, float threshold, float knee, Func<PixelPass, Fin<PixelPass>> spread, BlendingMode mode, float weight, Seq<Mask> masks) =>
        weight is 0f ? Option<PixelPass>.None
            : spread(new PixelPass.Positional(input, new PositionalOperation.BrightPass(threshold, knee))).Map(light => Some(input.Recolored(mode.Composite(input.Straight,
                new PixelPass.Positional(light, new PositionalOperation.Channels(input, ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceAlpha)).Straight,
                weight, masks.Map(mask => mask with { Matte = mask.Matte | Some(input) }), PixelAlphaCompositionMode.SrcAtop))));

    public static PixelPass Dirt(PixelPass light, PixelPass soil, float gain) =>
        BlendingMode.Multiply.Composite(light.Opaque, new PixelPass.Point(soil.Opaque, new ColorTransform.Affine(Matrix4x4.CreateScale(gain) with { Translation = Vector3.One })), 1f, [],
            PixelAlphaCompositionMode.SrcAtop);
}

internal static class Coverage {
    extension(PixelPass pass) {
        internal PixelPass Straight => new PixelPass.Positional(pass, new PositionalOperation.Unpremultiply()).Opaque;

        internal PixelPass Recolored(PixelPass color) => BlendingMode.Normal.Composite(pass, color.Opaque, 1f, [], PixelAlphaCompositionMode.SrcAtop);
    }
}
