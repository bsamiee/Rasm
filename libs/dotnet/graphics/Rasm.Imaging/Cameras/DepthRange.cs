using System.Numerics;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DepthRange(UnitsNet.Length Zero, UnitsNet.Length One) {
    public bool Linear { get; init; }

    public static DepthRange Of(shading_camera_depth coding)
        => coding.reciprocal switch {
            0u => new(Meters(coding.offset), Meters(coding.offset + coding.scale)) { Linear = true },
            _ => new(Meters(1d / coding.offset), Meters(1d / (coding.offset + coding.scale))),
        };

    public static DepthRange Around(Camera camera, (Vector3 Least, Vector3 Most) bounds) {
        double reach = Vector3.Distance(camera.ViewToWorld.Translation, Vector3.Lerp(bounds.Least, bounds.Most, 0.5f)) + 0.5d * Vector3.Distance(bounds.Least, bounds.Most);
        return camera.Lens is LensProjection.Orthographic ? new(Meters(reach), UnitsNet.Length.Zero) : new(Meters(double.PositiveInfinity), Meters(double.ScaleB(reach, -20)));
    }

    public shading_camera_depth Parameters(LensProjection lens) {
        bool even = Linear || lens is LensProjection.Orthographic;
        (double zero, double one) = ((double)Zero.Meters, (double)One.Meters);
        (double first, double last) = even ? (zero, one) : (1d / zero, 1d / one);
        return new() { scale = (float)(last - first), offset = (float)first, empty = zero > one ? 0f : 1f, reciprocal = even ? 0u : 1u };
    }

    public Option<UnitsNet.Length> At(float stored, LensProjection lens) {
        shading_camera_depth coding = Parameters(lens);
        double line = (double)coding.scale * stored + coding.offset;
        return stored != coding.empty && line > 0d ? Some(Meters(coding.reciprocal is 0u ? line : 1d / line)) : None;
    }

    private static UnitsNet.Length Meters(double distance) => UnitsNet.Length.FromMeters(distance);
}
