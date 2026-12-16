using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using Wacton.Unicolour;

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
        => light switch {
            var rgb when !Vector3.AllWhereAllBitsSet(Vector3.IsFinite(rgb)) => Fault.Of(ImagingReason.Range, light),
            var rgb when rgb.X == rgb.Y && rgb.Y == rgb.Z => this,
            var rgb => new HueRange(Center with { X = (float)(Euclid.Modulus(new Unicolour(ColourSpace.Rgb, rgb.X, rgb.Y, rgb.Z).Hsb.H + 60d, 360d) / 360d) }, Width, Softness),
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
