using System.Numerics;
using Rasm.Imaging.Color;

namespace Rasm.Imaging.Grade;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class HueRange {
    public static HueRange Open { get; } = Create(Vector3.Zero, Vector3.PositiveInfinity, Vector3.Zero);

    public Vector3 Center { get; }
    public Vector3 Width { get; }
    public Vector3 Softness { get; }

    public static bool HasHue(Vector3 light)
        => Vector3.AllWhereAllBitsSet(Vector3.IsFinite(light))
            && Vector3.Max(light, Vector3.Zero) is var rgb
            && float.Max(rgb.X, float.Max(rgb.Y, rgb.Z)) is > 0f and var peak
            && peak - float.Min(rgb.X, float.Min(rgb.Y, rgb.Z)) > peak / 100f;

    public static Fin<HueRange> Screen(Vector3 light, float tolerance = 0.18f, float softness = 0.12f)
        => Centered(light, Vector3.UnitY).Bind(Fin<HueRange> (center) => TryCreate(
            center, new(tolerance, 1.36f, float.PositiveInfinity), new(softness, 0.22f, 0f), out HueRange? made, out Fault<ImagingReason>? fault) ? made : fault);

    public Fin<HueRange> Around(Vector3 light) => Centered(light, Center).Map(center => center == Center ? this : new HueRange(center, Width, Softness));

    private static Fin<Vector3> Centered(Vector3 light, Vector3 center)
        => light switch {
            var rgb when !Vector3.AllWhereAllBitsSet(Vector3.IsFinite(rgb)) => Fault.Of(ImagingReason.Range, light),
            var rgb when rgb.X == rgb.Y && rgb.Y == rgb.Z => center,
            var rgb => center with { X = HexconeHue(rgb) },
        };

    public Option<ColorTransform> Graded(GradingStyle style, Gamut working, float shift, float saturation, float stops)
        => (shift, saturation, stops) is (0f, 1f, 0f) ? None : new ColorTransform.HueRange(this, style, working, shift, saturation, float.Exp2(stops), Isolated: false);

    public Option<ColorTransform> Isolated(GradingStyle style, Gamut working)
        => Width == Vector3.PositiveInfinity ? None : new ColorTransform.HueRange(this, style, working, 0f, 1f, 1f, Isolated: true);

    public ColorTransform Weight(GradingStyle style, Gamut working) => new ColorTransform.HueWeight(this, style, working);

    private static float HexconeHue(Vector3 rgb) {
        (double red, double green, double blue) = (rgb.X, rgb.Y, rgb.Z);
        double high = double.Max(red, double.Max(green, blue));
        double delta = high - double.Min(red, double.Min(green, blue));
        double sextant = red >= high
            ? 1d + (green - blue) / delta
            : green >= high
                ? 3d + (blue - red) / delta
                : 5d + (red - green) / delta;
        double turns = sextant / 6d;
        return (float)(turns - double.Floor(turns));
    }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref Vector3 center, ref Vector3 width, ref Vector3 softness)
        => validationError = Vector3.AllWhereAllBitsSet(Vector3.IsFinite(center) & Vector3.GreaterThanOrEqual(width, Vector3.Zero)
                & Vector3.IsFinite(softness) & Vector3.GreaterThanOrEqual(softness, Vector3.Zero))
            ? null
            : Fault.Of(ImagingReason.Range, (center, width, softness));
}
