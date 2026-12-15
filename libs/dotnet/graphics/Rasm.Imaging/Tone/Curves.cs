using System.Numerics;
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
        double filmFog = Metering.MiddleGray / (double.Pow(Metering.MiddleGray / black, 1d / slope) * double.Pow((1d - blackResponse) / (1d - grayResponse), 1d / filmPower) - 1d);
        Sigmoid curve = new((float)white, (float)filmFog, (float)filmPower, (float)paperPower);
        ReadOnlySpan<float> constants = [curve.White, curve.Offset, curve.Exponent, curve.Skew];
        return Fault.Unless(!constants.ContainsAnyExceptInRange(0f, float.MaxValue), ImagingReason.Range, (contrast, skew, black, peak)).Map(ToneCurveShape (_) => curve);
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
        => Fault.Unless(bias is > 0f and <= float.MaxValue, ImagingReason.Range, bias).Map(ToneCurveShape (_) => new Drago(bias, white, (float)WhiteTarget(peak)));

    private static double WhiteTarget(Luminance peak) => peak.Nits.ToDouble() / DynamicRange.Standard.WhiteLuminance;
}
