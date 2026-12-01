using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Iris {
    public int Blades { get; }
    public double Rotation { get; }
    public double Roundness { get; }
    public double Obstruction { get; }
    public double Squeeze { get; }

    public double Circumradius =>
        (2d * double.Asin(Roundness * double.SinPi(1d / Blades))) switch {
            var arc => double.Sqrt(double.Tau / (Blades * (double.SinPi(2d / Blades) + (arc - double.Sin(arc) is > 0d and var segment ? segment / (Roundness * Roundness) : 0d)))),
        };

    public double Reach => Circumradius / double.Min(Squeeze, 1d);

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref int blades, ref double rotation, ref double roundness, ref double obstruction, ref double squeeze) =>
        validationError = blades >= 3 && double.IsFinite(rotation) && roundness is >= 0d and <= 1d && obstruction is >= 0d and <= 1d
            && squeeze > 0d && float.IsNormal((float)squeeze) && float.IsNormal((float)(1d / squeeze))
                ? null
                : Fault.Of(ImagingReason.Range, (blades, rotation, roundness, obstruction, squeeze));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Bokeh {
    public static Fin<Option<PixelPass>> Depth(PixelPass input, PixelPass depth, Iris iris, double fringe, Camera camera, double cap) =>
        (from focus in camera.Focus
         from lens in camera.Rectilinear
         select new PixelPass.Positional(depth, new PositionalOperation.BokehDepth(focus, lens, cap)))
        .Traverse(radius => Gathered(input, iris, fringe, radius, cap, cap / 3d)).As();

    public static Fin<PixelPass> Focal(PixelPass input, Iris iris, double fringe, PixelExtent extent, DistanceField region, Matrix3x2 frame, float feather, int power, float cap) =>
        Gathered(input, iris, fringe, new PixelPass.Generated(extent, new ProceduralField.Focus(region, frame, feather, power, cap)), cap, 0d);

    private static Fin<PixelPass> Gathered(PixelPass input, Iris iris, double fringe, PixelPass radius, double cap, double smoothing) =>
        Gaussian.Taps(cap * iris.Reach).Map(PixelPass (_) => new PixelPass.Filtered(input, new ImageFilter.BokehGather(iris, fringe, radius, smoothing)));
}
