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

    public Fin<HueRange> Around(Vector3 light)
        => (High: float.Max(light.X, float.Max(light.Y, light.Z)), Low: float.Min(light.X, float.Min(light.Y, light.Z))) switch {
            (var high, var low) when high > low => TryCreate(
                Center with {
                    X = (light.X >= high, light.Y >= high) switch {
                        (true, _) => 1f + (light.Y - light.Z) / (high - low),
                        (false, true) => 3f + (light.Z - light.X) / (high - low),
                        (false, false) => 5f + (light.X - light.Y) / (high - low),
                    } / 6f,
                },
                Width,
                Softness,
                out HueRange? range,
                out Fault<ImagingReason>? fault)
                ? range
                : fault,
            _ => this,
        };

    public Option<ColorTransform> Graded(GradingStyle style, Gamut working, float shift, float saturation, float stops)
        => (shift, saturation, stops) is (0f, 1f, 0f) ? None : new ColorTransform.HueRange(this, style, working, shift, saturation, float.Exp2(stops), Isolated: false);

    public Option<ColorTransform> Isolated(GradingStyle style, Gamut working)
        => Width == Vector3.PositiveInfinity ? None : new ColorTransform.HueRange(this, style, working, 0f, 1f, 1f, Isolated: true);

    public ColorTransform Weight(GradingStyle style, Gamut working) => new ColorTransform.HueWeight(this, style, working);

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref Vector3 center, ref Vector3 width, ref Vector3 softness)
        => validationError = Vector3.AllWhereAllBitsSet(Vector3.IsFinite(center) & Vector3.GreaterThanOrEqual(width, Vector3.Zero) & Vector3.IsFinite(softness) & Vector3.GreaterThanOrEqual(softness, Vector3.Zero))
            ? null
            : Fault.Of(ImagingReason.Range, (center, width, softness));
}
