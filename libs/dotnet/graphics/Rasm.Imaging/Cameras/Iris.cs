using System.Numerics;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Video;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Iris {
    public static ImmutableArray<Vector2> Quadrature { get; } = [.. new GaussLegendreRule(-1d, 1d, 16).Samples];

    public int Blades { get; }
    public double Rotation { get; }
    public double Roundness { get; }
    public double Obstruction { get; }
    public double Squeeze { get; }

    public double Circumradius {
        get {
            double arc = 2d * double.Asin(Roundness * double.SinPi(1d / Blades));
            double segment = Roundness is 0d ? 0d : (arc - double.Sin(arc)) / Roundness / Roundness;
            return double.Sqrt(double.Tau / (Blades * (double.SinPi(2d / Blades) + segment)));
        }
    }

    public double Reach => Circumradius / double.Min(Squeeze, 1d);

    internal (double Across, double Down) Footprint(double radius, double transition) {
        double reach = radius * Circumradius + transition / 2d;
        return (reach / Squeeze, reach);
    }

    static partial void ValidateFactoryArguments(
        ref Fault<ImagingReason>? validationError, ref int blades, ref double rotation, ref double roundness, ref double obstruction, ref double squeeze)
        => validationError = blades >= 3 && double.IsFinite(rotation) && roundness is >= -1d and <= 1d && obstruction is >= 0d and <= 1d
            && squeeze is >= 0.5d and <= 2d
                ? null
                : Fault.Of(ImagingReason.Range, (blades, rotation, roundness, obstruction, squeeze));
}
