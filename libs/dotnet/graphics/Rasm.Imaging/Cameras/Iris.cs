using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record Iris {
    public static ImmutableArray<Vector2> Quadrature { get; } = [.. new GaussLegendreRule(-1d, 1d, 16).Samples];

    [Description("Distance from the middle to a corner, where 1 is the radius of a blur")]
    public float Circumradius => CameraTypes.imaging_iris_circumradius(Blades, Roundness);

    public double Reach => Circumradius / double.Min(Squeeze, 1d);

    internal (double Across, double Down) Footprint(double radius, double transition) {
        double reach = radius * Circumradius + transition / 2d;
        return (reach / Squeeze, reach);
    }
}
