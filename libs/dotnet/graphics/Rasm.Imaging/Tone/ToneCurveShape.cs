using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Tone;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ToneCurveShape {
    internal Seq<FrameStatistic> Statistics
        => this switch {
            Drago drago => drago.White.Statistics,
            ReinhardExtended extended => extended.White.Statistics,
            Hable hable => hable.White.Statistics,
            Sigmoid or Segmented or Reinhard => [],
        };

    // --- [CASES]

    public sealed record Sigmoid(float White, float Offset, float Exponent, float Skew) : ToneCurveShape;

    public sealed record Segmented(Vector2 Toe, float Shoulder, float End, float Top, float Gamma, float White) : ToneCurveShape;

    public sealed record Drago(float Bias, WhiteLevel White, float Scale) : ToneCurveShape;

    public sealed record Reinhard : ToneCurveShape;

    public sealed record ReinhardExtended(WhiteLevel White) : ToneCurveShape;

    public sealed record Hable(float A, float B, float C, float D, float E, float F, WhiteLevel White) : ToneCurveShape;

    // --- [FITS]

    public static Fin<ToneCurveShape> Fitted(float contrast, float skew, float black, Luminance peak) {
        double white = WhiteTarget(peak);
        double paperPower = double.Pow(5d, -skew);
        double grayResponse = double.Pow(Metering.MiddleGray / white, 1d / paperPower);
        double blackResponse = double.Pow(black / white, 1d / paperPower);
        double slope = contrast * (1d - Metering.MiddleGray) / (1d - grayResponse);
        double filmPower = slope / paperPower;
        double delta = black is 0f ? 0d
            : double.Log(Metering.MiddleGray / black) / slope + (SpecialFunctions.Log1p(-blackResponse) - SpecialFunctions.Log1p(-grayResponse)) / filmPower;
        double filmFog = black is 0f ? 0d : Metering.MiddleGray / (2d * double.Exp(delta / 2d) * double.Sinh(delta / 2d));
        Sigmoid curve = new((float)white, (float)filmFog, (float)filmPower, (float)paperPower);
        return Fault.Unless(
                curve is {
                    White: > Metering.MiddleGray and < float.PositiveInfinity, Offset: >= 0f and < float.PositiveInfinity,
                    Exponent: > 0f and < float.PositiveInfinity, Skew: > 0f and < float.PositiveInfinity,
                }
                && black is >= 0f and < Metering.MiddleGray,
                ImagingReason.Range, (contrast, skew, black, peak))
            .Map(ToneCurveShape (_) => curve);
    }

    public static ToneCurveShape Piecewise(float toeStrength, float toeLength, float shoulderAngle, float gamma, float shoulderStrength, float shoulderLength) {
        double toeX = 0.5d * double.Pow(double.Clamp(toeLength, 0d, 1d), 2.2d);
        double toeY = (1d - double.Clamp(toeStrength, 0d, 1d)) * toeX;
        double shoulderX = toeX + (1d - double.Clamp(shoulderLength, 1e-5d, 1d)) * (1d - toeY);
        double stops = double.Max(shoulderStrength, 0d);
        double white = toeX - toeY + double.Exp2(stops);
        double overshoot = double.Clamp(shoulderAngle, 0d, 1d) * stops;
        return new Segmented(new Vector2((float)toeX, (float)toeY), (float)shoulderX, (float)(white * (1d + 2d * overshoot)), (float)(1d + 0.5d * overshoot), gamma, (float)white);
    }

    public static Fin<ToneCurveShape> Biased(float bias, WhiteLevel white, Luminance peak)
        => from _ in Fault.Unless(bias is > 0f and <= 1f, ImagingReason.Range, bias)
           let target = (float)WhiteTarget(peak)
           from valid in Fault.Unless(target is > 0f and < float.PositiveInfinity, ImagingReason.Range, peak)
           from level in Fault.Unless(white is not WhiteLevel.Fixed fixedWhite || fixedWhite.Value is > 0f and < float.PositiveInfinity, ImagingReason.Range, white)
           select (ToneCurveShape)new Drago(bias, white, target);

    private static double WhiteTarget(Luminance peak) => peak.Nits.ToDouble() / DynamicRange.Standard.WhiteLuminance;
}
