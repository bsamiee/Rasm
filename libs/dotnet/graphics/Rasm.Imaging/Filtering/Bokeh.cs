using System.Numerics;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Iris {
    static Iris() {
        GaussLegendreRule rule = new(-1d, 1d, 16);
        Quadrature = [.. Enumerable.Range(0, rule.Order).Select(i => new Vector2((float)rule.GetAbscissa(i), (float)rule.GetWeight(i)))];
    }

    public static ImmutableArray<Vector2> Quadrature { get; }

    public int Blades { get; }
    public double Rotation { get; }
    public double Roundness { get; }
    public double Obstruction { get; }
    public double Squeeze { get; }

    public double Circumradius {
        get {
            double arc = 2d * double.Asin(Roundness * double.SinPi(1d / Blades));
            double segment = Roundness is 0d ? 0d : (arc - double.Sin(arc)) / (Roundness * Roundness);
            return double.Sqrt(double.Tau / (Blades * (double.SinPi(2d / Blades) + segment)));
        }
    }

    public double Reach => Circumradius / double.Min(Squeeze, 1d);

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref int blades, ref double rotation, ref double roundness, ref double obstruction, ref double squeeze)
        => validationError = blades >= 3 && double.IsFinite(rotation) && roundness is >= 0d and <= 1d && obstruction is >= 0d and <= 1d
            && squeeze is >= 0.5d and <= 2d
                ? null
                : Fault.Of(ImagingReason.Range, (blades, rotation, roundness, obstruction, squeeze));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Bokeh {
    public static Fin<Option<PixelPass>> Depth(PixelPass input, PixelPass depth, Iris iris, double fringe, Camera camera, VaryingNumber cap) {
        double reach = Gaussian.Reach(cap);
        return (from focus in camera.Focus
                from lens in camera.Rectilinear
                select new PositionalOperation.BokehDepth(focus, lens, reach, cap with { Value = reach is 0d ? 0f : (float)(cap.Value / reach) }))
            .Traverse(operation => Gathered(input, iris, fringe, new PixelPass.Positional(depth, operation), reach, reach / 3d)).As();
    }

    public static Fin<PixelPass> Focal(PixelPass input, Iris iris, double fringe, PixelExtent extent, DistanceField region, Matrix3x2 frame, float feather, int power, VaryingNumber cap) {
        PixelPass radius = new PixelPass.Generated(extent, new ProceduralField.Focus(region, frame, feather, power, cap.Value));
        PixelPass varied = cap.Coverage.Fold(radius, (plane, coverage) => {
            PixelPass sampled = new PixelPass.Filtered(coverage, new ImageFilter.Scale(extent, Sampling.Linear));
            Matrix4x4 gain = Matrix4x4.CreateScale(1f - cap.Least) with { Translation = new Vector3(cap.Least) };
            return plane.Times(new PixelPass.Point(sampled.Opaque, new ColorTransform.Affine(gain)));
        });
        return Gathered(input, iris, fringe, varied, Gaussian.Reach(cap), 0d);
    }

    private static Fin<PixelPass> Gathered(PixelPass input, Iris iris, double fringe, PixelPass radius, double cap, double smoothing)
        => Gaussian.Taps(cap * iris.Reach).Map(PixelPass (span) => span is 1 ? input : new PixelPass.Filtered(input, new ImageFilter.BokehGather(iris, fringe, radius, smoothing, cap)));
}
