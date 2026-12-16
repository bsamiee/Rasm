using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GradingRgbm(float Red, float Green, float Blue, float Master) {
    public static GradingRgbm Zero { get; } = new(0f, 0f, 0f, 0f);
    public static GradingRgbm Unit { get; } = new(1f, 1f, 1f, 1f);

    internal Vector3 Sum => new Vector3(Red, Green, Blue) + new Vector3(Master);

    internal Vector3 Product(float lowerBound = float.NegativeInfinity) => Vector3.Max(new(Red, Green, Blue), new(lowerBound)) * float.Max(Master, lowerBound);
}

public sealed record PrimaryCorrection(
    Vector3 Offset, float Anchor, Vector3 Scale, float Black, float White, Vector3 Power, float Saturation, float Vibrance, float ClampBlack, float ClampWhite);

public sealed record GradingPrimary(
    GradingRgbm Brightness, GradingRgbm Contrast, GradingRgbm Gamma, GradingRgbm Offset, GradingRgbm Exposure, GradingRgbm Lift, GradingRgbm Gain,
    float Saturation, float Vibrance, float Pivot, float PivotBlack, float PivotWhite, float ClampBlack, float ClampWhite) {
    private const float LowerBound = 0.01f;

    public static GradingPrimary Neutral(GradingStyle style)
        => new(
            GradingRgbm.Zero, GradingRgbm.Unit, GradingRgbm.Unit, GradingRgbm.Zero, GradingRgbm.Zero, GradingRgbm.Zero, GradingRgbm.Unit, 1f, 0f,
            style.Map(log: -0.2f, linear: Metering.MiddleGray, video: Metering.MiddleGray), 0f, 1f, float.NegativeInfinity, float.PositiveInfinity);

    public Option<ColorTransform> Graded(GradingStyle style, Gamut working) {
        float white = float.Max(PivotWhite, PivotBlack + LowerBound);
        PrimaryCorrection correction = style.Switch(
            log: () => Corrected(Brightness.Sum * (6.25f / 1023f), 0.5f + Pivot * 0.5f, Contrast.Product(), PivotBlack, white, Vector3.One / Gamma.Product(LowerBound)),
            linear: () => {
                Vector3 stops = Exposure.Sum;
                return Corrected(Offset.Sum, 0f, new(float.Exp2(stops.X), float.Exp2(stops.Y), float.Exp2(stops.Z)),
                    0f, Metering.MiddleGray * float.Exp2(Pivot), Contrast.Product(LowerBound));
            },
            video: () => {
                Vector3 lift = Lift.Sum;
                Vector3 scale = new Vector3(white - PivotBlack) / Nonzero(new Vector3(white) / Nonzero(Gain.Product()) + lift - new Vector3(PivotBlack));
                return Corrected(Offset.Sum + lift, PivotBlack, scale, PivotBlack, white, Vector3.One / Gamma.Product(LowerBound));
            });
        return correction is { Saturation: 1f, Vibrance: 0f, ClampBlack: float.NegativeInfinity, ClampWhite: float.PositiveInfinity }
            && correction.Offset == Vector3.Zero && correction.Scale == Vector3.One && correction.Power == Vector3.One
                ? None
                : Some<ColorTransform>(new ColorTransform.Primary(correction, working));

        PrimaryCorrection Corrected(Vector3 offset, float anchor, Vector3 scale, float low, float high, Vector3 power)
            => new(offset, anchor, scale, low, high, power, Saturation, Vibrance, float.Min(ClampBlack, ClampWhite), ClampWhite);

        static Vector3 Nonzero(Vector3 value) => Vector3.ConditionalSelect(Vector3.IsZero(value), Vector3.One, value);
    }
}

public sealed record GradingWheels(GradingRgbm Global, GradingRgbm Shadows, GradingRgbm Midtones, GradingRgbm Highlights, float ShadowsEnd, float HighlightsStart, float HighlightsWidth) {
    public Option<ColorTransform> Graded(Gamut working)
        => Seq(Global, Shadows, Midtones, Highlights).ForAll(static wheel => wheel.Product() == Vector3.One) ? None : Some<ColorTransform>(new ColorTransform.Wheels(this, working));
}
