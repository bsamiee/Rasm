using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Filtering;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Iris {
    public static Iris Circular { get; } = new(3, 0d, 1d, 0d, 1d);

    public int Blades { get; }
    public double Rotation { get; }
    public double Roundness { get; }
    public double Obstruction { get; }
    public double Squeeze { get; }

    public double Circumradius =>
        double.Asin(Roundness * double.SinPi(1d / Blades)) switch {
            var beta => double.Sqrt(double.Pi / (Blades / 2d * (double.Sin(double.Tau / Blades) + (Roundness is 0d ? 0d : ((2d * beta) - double.Sin(2d * beta)) / (Roundness * Roundness))))),
        };

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref int blades, ref double rotation, ref double roundness, ref double obstruction, ref double squeeze) =>
        validationError = blades >= 3 && double.IsFinite(rotation) && roundness is >= 0d and <= 1d && obstruction is >= 0d and <= 1d && double.IsFinite(squeeze) && squeeze > 0d ? null
            : Fault.Of(ImagingReason.Range, (blades, rotation, roundness, obstruction, squeeze));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Bokeh {
    public static Option<PixelPass> Depth(PixelPass input, Iris iris, double fringe, Camera camera, double cap) =>
        camera.Focus.IsSome && camera.Lens is Projection.Rectilinear
            ? Some<PixelPass>(new PixelPass.Filtered(input,
                new ImageFilter.BokehGather(iris, fringe, new PixelPass.Positional(new PixelPass.Guide(GuideRole.Depth), new PositionalOperation.BokehDepth(camera, cap)), cap / 3d)))
            : None;

    public static PixelPass Focal(PixelPass input, Iris iris, double fringe, PixelExtent extent, DistanceField region, Matrix3x2 frame, float feather, int power, float cap) =>
        new PixelPass.Filtered(input, new ImageFilter.BokehGather(iris, fringe, new PixelPass.Generated(extent, new ProceduralField.Focus(region, frame, feather, power, cap)), 0d));
}
