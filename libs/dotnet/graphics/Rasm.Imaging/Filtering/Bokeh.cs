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
        Quadrature = [.. rule.Abscissas.Zip(rule.Weights, static (node, weight) => new Vector2((float)node, (float)weight))];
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

    static partial void ValidateFactoryArguments(
        ref Fault<ImagingReason>? validationError, ref int blades, ref double rotation, ref double roundness, ref double obstruction, ref double squeeze)
        => validationError = blades >= 3 && double.IsFinite(rotation) && roundness is >= 0d and <= 1d && obstruction is >= 0d and <= 1d
            && squeeze is >= 0.5d and <= 2d
                ? null
                : Fault.Of(ImagingReason.Range, (blades, rotation, roundness, obstruction, squeeze));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Bokeh {
    public static Fin<Option<PixelPass>> Depth(
        PixelPass input, PixelPass depth, Iris iris, double fringe, Camera camera, VaryingNumber cap, float catEye = 0f, float swirl = 0f, float highlights = 0f)
        => from valid in Validated(fringe, catEye, swirl, highlights)
           let reach = Gaussian.Reach(cap)
           from pass in (from focus in camera.Focus
                         from lens in camera.Rectilinear
                         select new PositionalOperation.BokehDepth(focus, lens, reach, cap with { Value = reach is 0d ? 0f : (float)(cap.Value / reach) }))
               .Traverse(operation => Gathered(input, new ImageFilter.BokehGather(
                   iris, fringe, new PixelPass.Positional(depth, operation), reach / 3d, reach, CatEye: catEye, Swirl: swirl, Highlights: highlights, Depth: Some(depth)))).As()
           select pass;

    public static Fin<PixelPass> Focal(
        PixelPass input, Iris iris, double fringe, PixelExtent extent, DistanceField region, Matrix3x2 frame, float feather, int power, VaryingNumber cap,
        float catEye = 0f, float swirl = 0f, float highlights = 0f)
        => from valid in Validated(fringe, catEye, swirl, highlights)
           from shape in Fault.Unless(float.IsFinite(feather) && feather > 0f && power > 0, ImagingReason.Range, (feather, power))
           let radius = new PixelPass.Generated(extent, new ProceduralField.Focus(region, frame, feather, power, cap.Value))
           let varied = cap.Coverage.Fold<PixelPass>(radius, (plane, coverage) => {
               PixelPass sampled = new PixelPass.Filtered(coverage, new ImageFilter.Scale(extent, Sampling.Linear));
               Matrix4x4 gain = Matrix4x4.CreateScale(1f - cap.Least) with { Translation = new Vector3(cap.Least) };
               return plane.Times(new PixelPass.Point(sampled, new ColorTransform.Affine(gain)));
           })
           from gathered in Gathered(input, new ImageFilter.BokehGather(iris, fringe, varied, 0d, Gaussian.Reach(cap), CatEye: catEye, Swirl: swirl, Highlights: highlights))
           select gathered;

    internal static Fin<Unit> Validated(double fringe, float catEye, float swirl, float highlights)
        => Fault.Unless(double.IsFinite(fringe) && catEye is >= 0f and <= 1f && float.IsFinite(swirl) && highlights is >= 0f and < float.PositiveInfinity,
            ImagingReason.Range, (fringe, catEye, swirl, highlights));

    private static Fin<PixelPass> Gathered(PixelPass input, ImageFilter.BokehGather gather)
        => Gaussian.Taps(gather.Cap * gather.Iris.Reach)
            .Map(PixelPass (span) => span is 1 || gather.Iris.Obstruction is 1d ? input : new PixelPass.Filtered(input, gather));
}
