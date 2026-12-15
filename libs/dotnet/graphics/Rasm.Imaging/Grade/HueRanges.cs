using System.Numerics;
using Rasm.Imaging.Color;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class HueRange {
    private const float Sextant = 1f / 6f;

    public static HueRange Open { get; } = Create(Vector3.Zero, Vector3.PositiveInfinity, Vector3.Zero);

    public Vector3 Center { get; }
    public Vector3 Width { get; }
    public Vector3 Softness { get; }

    public static HueRange Around(Vector3 light) {
        float high = float.Max(light.X, float.Max(light.Y, light.Z));
        float low = float.Min(light.X, float.Min(light.Y, light.Z));
        return (high - low) switch {
            > 0f and var chroma => Create(
                new Vector3(Sextant * (light.X >= high ? 1f + (light.Y - light.Z) / chroma : light.Y >= high ? 3f + (light.Z - light.X) / chroma : 5f + (light.X - light.Y) / chroma), 0f, 0f),
                new Vector3(Sextant, float.PositiveInfinity, float.PositiveInfinity), new Vector3(Sextant / 2f, 0f, 0f)),
            _ => Open,
        };
    }

    public Option<ColorTransform> Graded(GradingStyle style, Gamut working, float shift, float saturation, float stops)
        => (shift, saturation, stops) is (0f, 1f, 0f) ? None : new ColorTransform.HueRange(this, style, working, shift, saturation, float.Exp2(stops), Isolated: false);

    public Option<ColorTransform> Isolated(GradingStyle style, Gamut working)
        => Width == Vector3.PositiveInfinity ? None : new ColorTransform.HueRange(this, style, working, 0f, 1f, 1f, Isolated: true);

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref Vector3 center, ref Vector3 width, ref Vector3 softness)
        => validationError = Vector3.AllWhereAllBitsSet(Vector3.IsFinite(center) & Vector3.GreaterThanOrEqual(width, Vector3.Zero) & Vector3.IsFinite(softness) & Vector3.GreaterThanOrEqual(softness, Vector3.Zero))
            ? null
            : Fault.Of(ImagingReason.Range, (center, width, softness));
}
