using System.Numerics;
using Rasm.Imaging.Color;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class HueRange {
    public static HueRange Open { get; } = Create(Vector3.Zero, Vector3.PositiveInfinity, Vector3.Zero);

    public Vector3 Center { get; }
    public Vector3 Width { get; }
    public Vector3 Softness { get; }

    public static Fin<HueRange> Screen(Vector3 light, float tolerance = 0.18f, float softness = 0.12f)
        => TryCreate(new(0f, 1f, 0f), new(tolerance, 1.36f, float.PositiveInfinity), new(softness, 0.22f, 0f), out HueRange? made, out Fault<ImagingReason>? fault)
            ? made.Around(light)
            : fault;

    public Fin<HueRange> Around(Vector3 light)
        => light switch {
            var rgb when !Vector3.AllWhereAllBitsSet(Vector3.IsFinite(rgb)) => Fault.Of(ImagingReason.Range, light),
            var rgb when rgb.X == rgb.Y && rgb.Y == rgb.Z => this,
            var rgb => new HueRange(Center with { X = HexconeHue(rgb) }, Width, Softness),
        };

    public Option<ColorTransform> Graded(GradingStyle style, Gamut working, float shift, float saturation, float stops)
        => (shift, saturation, stops) is (0f, 1f, 0f) ? None : new ColorTransform.HueRange(this, style, working, shift, saturation, float.Exp2(stops), Isolated: false);

    public Option<ColorTransform> Isolated(GradingStyle style, Gamut working)
        => Width == Vector3.PositiveInfinity ? None : new ColorTransform.HueRange(this, style, working, 0f, 1f, 1f, Isolated: true);

    public ColorTransform Weight(GradingStyle style, Gamut working) => new ColorTransform.HueWeight(this, style, working);

    private static float HexconeHue(Vector3 rgb) {
        float high = float.Max(rgb.X, float.Max(rgb.Y, rgb.Z));
        float low = float.Min(rgb.X, float.Min(rgb.Y, rgb.Z));
        float delta = high - low;
        float sextant = rgb.X >= high
            ? 1f + (rgb.Y - rgb.Z) / delta
            : rgb.Y >= high
                ? 3f + (rgb.Z - rgb.X) / delta
                : 5f + (rgb.X - rgb.Y) / delta;
        float turns = sextant / 6f;
        return turns - float.Floor(turns);
    }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref Vector3 center, ref Vector3 width, ref Vector3 softness)
        => validationError = Vector3.AllWhereAllBitsSet(Vector3.IsFinite(center) & Vector3.GreaterThanOrEqual(width, Vector3.Zero) & Vector3.IsFinite(softness) & Vector3.GreaterThanOrEqual(softness, Vector3.Zero))
            ? null
            : Fault.Of(ImagingReason.Range, (center, width, softness));
}
