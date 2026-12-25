using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Tone;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ToneCurveShape {
    public sealed record Sigmoid(float White, float Offset, float Exponent, float Skew) : ToneCurveShape;

    public sealed record Segmented(Vector2 Toe, float Shoulder, float End, float Top, float Gamma, float White) : ToneCurveShape;

    public sealed record Drago(float Bias, WhiteLevel White, float Scale) : ToneCurveShape;

    public sealed record Reinhard : ToneCurveShape;

    public sealed record ReinhardExtended(WhiteLevel White) : ToneCurveShape;

    public sealed record Hable(float A, float B, float C, float D, float E, float F, WhiteLevel White) : ToneCurveShape;

    [Description("Curve that holds middle gray and its contrast whatever the display's peak")]
    public sealed record Peak(float Contrast, float ShownGray, float White) : ToneCurveShape;

    internal Seq<FrameStatistic> Statistics
        => this switch {
            Drago drago => drago.White.Statistics,
            ReinhardExtended extended => extended.White.Statistics,
            Hable hable => hable.White.Statistics,
            Sigmoid or Segmented or Reinhard or Peak => [],
        };

    internal Fin<Unit> Validated()
        => Fault.Unless(this switch {
            Sigmoid curve => curve.White is > Metering.MiddleGray and < float.PositiveInfinity
                && curve.Offset is >= 0f and < float.PositiveInfinity && Positive(curve.Exponent) && Positive(curve.Skew),
            Segmented curve => curve.Toe.X is >= 0f && curve.Toe.Y is >= 0f && curve.Toe.X < curve.Shoulder
                && curve.Shoulder < curve.End && Positive(curve.End) && Positive(curve.Gamma) && Positive(curve.White)
                && Positive(curve.Top) && curve.Top > curve.Toe.Y + curve.Shoulder - curve.Toe.X,
            Drago curve => curve.Bias is > 0f and <= 1f && Positive(curve.Scale) && ValidWhite(curve.White),
            Peak curve => Positive(curve.Contrast) && curve.ShownGray is > 0f && curve.White > curve.ShownGray && float.IsFinite(curve.White),
            Reinhard => true,
            ReinhardExtended curve => ValidWhite(curve.White),
            Hable curve => curve.A is >= 0f and < float.PositiveInfinity && curve.B is >= 0f and < float.PositiveInfinity
                && float.IsFinite(curve.C) && curve.D is >= 0f and < float.PositiveInfinity
                && float.IsFinite(curve.E / curve.F) && Positive(curve.F) && ValidWhite(curve.White),
        }, ImagingReason.Range, this);

    public static Fin<ToneCurveShape> Fitted(float contrast, float skew, float black, Luminance peak) {
        double white = WhiteTarget(peak);
        double paperPower = double.Pow(5d, -skew);
        double grayResponse = double.Pow(Metering.MiddleGray / white, 1d / paperPower);
        double blackResponse = double.Pow(black / white, 1d / paperPower);
        double slope = contrast * (1d - Metering.MiddleGray) / (1d - grayResponse);
        double filmPower = slope / paperPower;
        double delta = black is 0f ? 0d
            : double.Log(Metering.MiddleGray / black) / slope + (SpecialFunctions.Log1p(-blackResponse) - SpecialFunctions.Log1p(-grayResponse)) / filmPower;
        double filmFog = black is 0f ? 0d : Metering.MiddleGray / SpecialFunctions.Expm1(delta);
        Sigmoid curve = new((float)white, (float)filmFog, (float)filmPower, (float)paperPower);
        return Fault.Unless(black is >= 0f and < Metering.MiddleGray, ImagingReason.Range, black)
            .Bind(_ => curve.Validated()).Map(ToneCurveShape (_) => curve);
    }

    public static ToneCurveShape Piecewise(float toeStrength, float toeLength, float shoulderAngle, float gamma, float shoulderStrength, float shoulderLength) {
        double toeX = 0.5d * double.Pow(double.Clamp(toeLength, 0d, 1d), 2.2d);
        double toeY = (1d - double.Clamp(toeStrength, 0d, 1d)) * toeX;
        double shoulderX = toeX + (1d - double.Clamp(shoulderLength, 1e-5d, 1d - 1e-5d)) * (1d - toeY);
        double stops = double.Max(shoulderStrength, 0d);
        double white = toeX - toeY + double.Exp2(stops);
        double overshoot = double.Clamp(shoulderAngle, 0d, 1d) * stops;
        return new Segmented(new Vector2((float)toeX, (float)toeY), (float)shoulderX, (float)(white * (1d + 2d * overshoot)), (float)(1d + 0.5d * overshoot), gamma, (float)white);
    }

    public static Fin<ToneCurveShape> Biased(float bias, WhiteLevel white, Luminance peak) {
        Drago curve = new(bias, white, (float)WhiteTarget(peak));
        return curve.Validated().Map(ToneCurveShape (_) => curve);
    }

    private static bool ValidWhite(WhiteLevel level) => level is not WhiteLevel.Fixed fixedWhite || Positive(fixedWhite.Value);

    private static bool Positive(float value) => value is > 0f and < float.PositiveInfinity;

    private static double WhiteTarget(Luminance peak) => peak.Nits.ToDouble() / DynamicRange.Standard.WhiteLuminance;
}
