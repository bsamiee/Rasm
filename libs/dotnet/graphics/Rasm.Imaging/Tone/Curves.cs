using System.Numerics;
using Rasm.Imaging.Color;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Tone;

// --- [MODELS] --------------------------------------------------------------------------

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ToneCurveShape {
    public virtual Seq<FrameStatistic> Statistics => [];

    public sealed record Sigmoid(float White, float Paper, float Offset, float Exponent, float Skew) : ToneCurveShape;

    public sealed record Segmented(Vector2 Toe, Vector2 Shoulder, float End, float Top, float Gamma, float White) : ToneCurveShape;

    public sealed record Drago(float Bias, WhiteLevel White, float Scale) : ToneCurveShape {
        public override Seq<FrameStatistic> Statistics => White.Statistics;
    }

    public sealed record Reinhard : ToneCurveShape;

    public sealed record ReinhardExtended(WhiteLevel White) : ToneCurveShape {
        public override Seq<FrameStatistic> Statistics => White.Statistics;
    }

    public sealed record Hable(float A, float B, float C, float D, float E, float F, WhiteLevel White) : ToneCurveShape {
        public override Seq<FrameStatistic> Statistics => White.Statistics;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ToneCurve {
    public static ToneCurveShape Sigmoid(float contrast, float skew, float black, Luminance peak) {
        const double gray = Metering.MiddleGray;
        double ceiling = peak.Nits.ToDouble() / DynamicRange.Standard.WhiteLuminance;
        double bend = double.Pow(5d, -skew);
        double power = contrast * (1d - gray) / (bend * (1d - double.Pow(gray / ceiling, 1d / bend)));
        double towardGray = double.Pow(ceiling / gray, 1d / bend) - 1d;
        double floor = double.Pow(black, 1d / bend);
        double lifted = double.Pow(towardGray * floor, 1d / power);
        double fog = gray * lifted / (double.Pow(1d - floor, 1d / power) - lifted);
        return new ToneCurveShape.Sigmoid((float)ceiling, (float)(double.Pow(fog + gray, power) * towardGray), (float)fog, (float)power, (float)bend);
    }

    public static ToneCurveShape Piecewise(float toeStrength, float toeLength, float shoulderAngle, float gamma, float shoulderStrength, float shoulderLength) {
        double toeX = 0.5d * double.Pow(toeLength, 2.2d);
        double toeY = (1d - toeStrength) * toeX;
        double shoulderX = toeX + ((1d - shoulderLength) * (1d - toeY));
        double white = toeX + (1d - toeY) + double.Exp2(shoulderStrength) - 1d;
        double overshoot = shoulderAngle * shoulderStrength;
        return new ToneCurveShape.Segmented(
            new Vector2((float)toeX, (float)toeY), new Vector2((float)shoulderX, (float)(toeY + shoulderX - toeX)),
            (float)(white * (1d + (2d * overshoot))), (float)(1d + (0.5d * overshoot)), gamma, (float)white);
    }

    public static ToneCurveShape Drago(float bias, WhiteLevel white, Luminance peak) =>
        new ToneCurveShape.Drago(bias, white, (float)(peak.Nits.ToDouble() / DynamicRange.Standard.WhiteLuminance));
}
