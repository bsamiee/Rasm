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
        PrimaryCorrection correction = Correction(style);
        return correction == (Neutral(style) with { Pivot = Pivot, PivotBlack = PivotBlack, PivotWhite = PivotWhite }).Correction(style)
            ? None
            : Some<ColorTransform>(new ColorTransform.Primary(correction, working));
    }

    private PrimaryCorrection Correction(GradingStyle style) {
        static Vector3 Nonzero(Vector3 value) => Vector3.ConditionalSelect(Vector3.IsZero(value), Vector3.One, value);
        (float white, Vector3 stops) = (float.Max(PivotWhite, PivotBlack + LowerBound), Exposure.Sum);
        PrimaryCorrection log = new(
            Brightness.Sum * 6.25f / 1023f, 0.5f + Pivot * 0.5f, Contrast.Product(), PivotBlack, white, Vector3.One / Gamma.Product(LowerBound),
            Saturation, Vibrance, float.Min(ClampBlack, ClampWhite), ClampWhite);
        return style.Map(
            log: log,
            linear: log with {
                Offset = Offset.Sum,
                Anchor = 0f,
                Scale = new(float.Exp2(stops.X), float.Exp2(stops.Y), float.Exp2(stops.Z)),
                Black = 0f,
                White = Metering.MiddleGray * float.Exp2(Pivot),
                Power = Contrast.Product(LowerBound),
            },
            video: log with {
                Offset = Offset.Sum + Lift.Sum,
                Anchor = PivotBlack,
                Scale = new Vector3(white - PivotBlack) / Nonzero(new Vector3(white) / Nonzero(Gain.Product()) + Lift.Sum - new Vector3(PivotBlack)),
            });
    }
}

public sealed record GradingWheels(GradingRgbm Global, GradingRgbm Shadows, GradingRgbm Midtones, GradingRgbm Highlights, float ShadowsEnd, float HighlightsStart, float HighlightsWidth) {
    public Option<ColorTransform> Graded(Gamut working)
        => Seq(Global, Shadows, Midtones, Highlights).ForAll(static wheel => wheel.Product() == Vector3.One) ? None : Some<ColorTransform>(new ColorTransform.Wheels(this, working));
}
