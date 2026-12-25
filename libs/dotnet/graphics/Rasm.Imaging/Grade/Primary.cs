using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Grade;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GradingRgbm(float Red, float Green, float Blue, float Master) {
    public static GradingRgbm Zero { get; } = new(0f, 0f, 0f, 0f);
    public static GradingRgbm Unit { get; } = new(1f, 1f, 1f, 1f);

    internal Vector3 Sum => new Vector3(Red, Green, Blue) + new Vector3(Master);

    internal Vector3 Product(float lowerBound = float.NegativeInfinity) => Vector3.Max(new(Red, Green, Blue), new(lowerBound)) * float.Max(Master, lowerBound);
}

public sealed record PrimaryCorrection(
    Vector3 Offset, float Anchor, Vector3 Scale, float Black, float White, Vector3 Power, float Saturation, float Vibrance, float ClampBlack, float ClampWhite) {
    [Description("Light added to black, which fades out toward 1")] public Vector3 Lift { get; init; }
    [Description("Share of the hue a power on each channel keeps")] public float PreserveHue { get; init; }

    public bool IsIdentity => Lift == Vector3.Zero && Saturation is 1f && Vibrance is 0f && ClampBlack is float.NegativeInfinity && ClampWhite is float.PositiveInfinity
        && Offset == Vector3.Zero && Scale == Vector3.One && Power == Vector3.One;
}

public sealed record GradingPrimary(
    GradingRgbm Brightness, GradingRgbm Contrast, GradingRgbm Gamma, GradingRgbm Offset, GradingRgbm Exposure, GradingRgbm Lift, GradingRgbm Gain,
    float Saturation, float Vibrance, float Pivot, float PivotBlack, float PivotWhite, float ClampBlack, float ClampWhite) {
    private const float LowerBound = 0.01f;

    public static GradingPrimary Neutral(GradingStyle style)
        => new(
            GradingRgbm.Zero, GradingRgbm.Unit, GradingRgbm.Unit, GradingRgbm.Zero, GradingRgbm.Zero, GradingRgbm.Zero, GradingRgbm.Unit, 1f, 0f,
            style.Map(log: -0.2f, linear: 0f, video: Metering.MiddleGray), 0f, 1f, float.NegativeInfinity, float.PositiveInfinity);

    public Option<ColorTransform> Graded(GradingStyle style, Gamut working) {
        float white = float.Max(PivotWhite, PivotBlack + LowerBound);
        PrimaryCorrection correction = style.Switch(
            (Self: this, White: white),
            log: static state => state.Self.Corrected(
                state.Self.Brightness.Sum * (6.25f / 1023f), 0.5f + state.Self.Pivot * 0.5f, state.Self.Contrast.Product(),
                state.Self.PivotBlack, state.White, Vector3.One / state.Self.Gamma.Product(LowerBound)),
            linear: static state => {
                Vector3 stops = state.Self.Exposure.Sum;
                return state.Self.Corrected(state.Self.Offset.Sum, 0f, new(float.Exp2(stops.X), float.Exp2(stops.Y), float.Exp2(stops.Z)),
                    0f, Metering.MiddleGray * float.Exp2(state.Self.Pivot), state.Self.Contrast.Product(LowerBound));
            },
            video: static state => {
                Vector3 lift = state.Self.Lift.Sum;
                Vector3 scale = new Vector3(state.White - state.Self.PivotBlack)
                    / Nonzero(new Vector3(state.White) / Nonzero(state.Self.Gain.Product()) + lift - new Vector3(state.Self.PivotBlack));
                return state.Self.Corrected(
                    state.Self.Offset.Sum + lift, state.Self.PivotBlack, scale, state.Self.PivotBlack, state.White, Vector3.One / state.Self.Gamma.Product(LowerBound));
            });
        return correction.IsIdentity ? None : new ColorTransform.Primary(correction, working);
    }

    private PrimaryCorrection Corrected(Vector3 offset, float anchor, Vector3 scale, float low, float high, Vector3 power)
        => new(offset, anchor, scale, low, high, power, Saturation, Vibrance, float.Min(ClampBlack, ClampWhite), ClampWhite);

    private static Vector3 Nonzero(Vector3 value) => Vector3.ConditionalSelect(Vector3.IsZero(value), Vector3.One, value);
}

public sealed record GradingWheels(
    GradingRgbm Global, GradingRgbm Shadows, GradingRgbm Midtones, GradingRgbm Highlights, float ShadowsEnd, float HighlightsStart, float HighlightsWidth,
    float ShadowSaturation = 1f, float MidtoneSaturation = 1f, float HighlightSaturation = 1f) {
    public Option<ColorTransform> Graded(Gamut working)
        => ShadowSaturation is 1f && MidtoneSaturation is 1f && HighlightSaturation is 1f
            && Seq(Global, Shadows, Midtones, Highlights).ForAll(static wheel => wheel.Product() == Vector3.One)
            ? None
            : Some<ColorTransform>(new ColorTransform.Wheels(this, working));
}
