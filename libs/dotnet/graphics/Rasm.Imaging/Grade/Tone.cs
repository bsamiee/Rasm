using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GradingStyle {
    private const float LinearShift = -0.000157849851665374f;

    public static readonly GradingStyle Log = new("log", top: 1f, contrastTop: 1f, bottom: 0f, pivot: 0.4f, low: 0f, high: 1f, saturationScale: 4f, encoding: None);
    public static readonly GradingStyle Linear = new(
        "linear", top: 7.5f, contrastTop: 6.5f, bottom: -5.5f, pivot: 0f, low: -7f, high: 7f, saturationScale: 1.4f,
        encoding: Some(LogCurve.Of(2f, Vector3.One, new(-float.Log2(Metering.MiddleGray + LinearShift)), Vector3.One, new(LinearShift), new(0.0041318374739483946f))));
    public static readonly GradingStyle Video = new("video", top: 1f, contrastTop: 1f, bottom: 0f, pivot: 0.4f, low: 0f, high: 1f, saturationScale: 1.25f, encoding: None);

    internal float Top { get; }
    internal float ContrastTop { get; }
    internal float Bottom { get; }
    internal float Pivot { get; }
    internal float Low { get; }
    internal float High { get; }
    public float SaturationScale { get; }
    public Option<LogCurve> Encoding { get; }
}

public sealed record GradingRgbmsw(float Red, float Green, float Blue, float Master, float Start, float Width) {
    internal GradingRgbmsw(float start, float width) : this(1f, 1f, 1f, 1f, start, width) { }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ZoneCurve {
    public sealed record Identity : ZoneCurve;

    public sealed record Forward(CurveKnots Knots) : ZoneCurve;

    public sealed record Inverse(CurveKnots Knots, float Anchor, float Gain) : ZoneCurve;

    public sealed record Tailed(Inverse Below, float Start, float Quadratic, float Linear, float Constant) : ZoneCurve;
}

public sealed record ToneZone(ZoneCurve Red, ZoneCurve Green, ZoneCurve Blue, ZoneCurve Master);

public sealed record GradingTone(GradingRgbmsw Blacks, GradingRgbmsw Shadows, GradingRgbmsw Midtones, GradingRgbmsw Highlights, GradingRgbmsw Whites, float SContrast = 1f) {
    private static readonly ZoneCurve s_identity = new ZoneCurve.Identity();

    public static GradingTone Neutral(GradingStyle style) => style.Switch(
        log: static () => new GradingTone(new(0.4f, 0.4f), new(0.5f, 0f), new(0.4f, 0.6f), new(0.3f, 1f), new(0.4f, 0.5f)),
        linear: static () => new GradingTone(new(0f, 4f), new(2f, -7f), new(0f, 8f), new(-2f, 9f), new(0f, 8f)),
        video: static () => new GradingTone(new(0.4f, 0.4f), new(0.6f, 0f), new(0.4f, 0.7f), new(0.2f, 1f), new(0.5f, 0.5f)));

    public Option<ColorTransform> Graded(GradingStyle style) {
        CurveKnots Highlight(float value) => FauxCubic(float.Min(Highlights.Start, Highlights.Width - 0.01f), Highlights.Width, 1f, Slope(value));
        CurveKnots Shadow(float value) => FauxCubic(Shadows.Width, float.Max(Shadows.Start, Shadows.Width + 0.01f), Slope(value), 1f);
        (CurveKnots highlight, CurveKnots shadow) = (Highlight(Highlights.Master), Shadow(Shadows.Master));
        (float white0, float white1) = (Evaluate(highlight, Highlights.Master < 1f, Whites.Start), Evaluate(highlight, Highlights.Master < 1f, Whites.Start + Whites.Width));
        (float black0, float black1) = (Evaluate(shadow, Shadows.Master > 1f, Blacks.Start - Blacks.Width), Evaluate(shadow, Shadows.Master > 1f, Blacks.Start));
        float width = float.Clamp(Midtones.Width, 0.01f, (style.Top - style.Bottom) * 0.95f);
        float center = float.Clamp(Midtones.Start, style.Bottom + (width * 0.51f), style.Top - (width * 0.51f));
        float balance = (center - (width * 0.25f) - style.Bottom) / (style.Top - center - (width * 0.25f));
        float contrast = SContrast > 1f ? 1f / (1.8125f - (0.8125f * float.Min(SContrast, 1.99f))) : 0.28125f + (0.71875f * float.Max(SContrast, 0.01f));
        float near = 0.25f / contrast;
        float far = float.Max((2f / (contrast + 1f)) - near, 0.3f + (0.7f * near));
        float end = (1.75f - (contrast * far)) / (2f - near - far);
        (float belowPivot, float abovePivot) = (style.Pivot - style.Bottom, style.ContrastTop - style.Pivot);
        Seq<ToneZone> zones = [
            Zone(Midtones, value => (0.9f * (float.Clamp(value, 0.01f, 1.99f) - 1f)) switch {
                var lean => Forward(Knots((style.Bottom, style.Bottom, 1f), [
                    (center - (width * 0.5f), 1f + (0.4f * lean * float.Min(1f, 1f / balance))), (center - (width * 0.25f), 1f + lean),
                    (center + (width * 0.25f), 1f - lean), (center + (width * 0.5f), 1f - (0.4f * lean * float.Min(1f, balance))), (style.Top, 1f)])),
            }),
            Zone(Highlights, value => value >= 1f ? Forward(Highlight(value)) : new ZoneCurve.Inverse(Highlight(value), 0f, 1f)),
            Zone(Whites, value => {
                float slope = Slope(value);
                float gain = (1f + slope) * 0.5f;
                float quadratic = 0.5f * (1f - slope) / (slope * (0.01f + (0.99f * slope)) * (white1 - white0));
                float linear = (1f / slope) - (2f * quadratic * white1);
                CurveKnots knots = Knots((white0, white0, 1f), [(white1, slope)]);
                return value <= 1f ? Forward(knots) : new ZoneCurve.Tailed(
                    new ZoneCurve.Inverse(knots, white0, gain), white1, quadratic, linear, ((white1 - white0) / gain) + white0 - (white1 * (linear + (quadratic * white1))));
            }),
            Zone(Shadows, value => value <= 1f ? Forward(Shadow(value)) : new ZoneCurve.Inverse(Shadow(value), 0f, 1f)),
            Zone(Blacks, value => {
                float slope = Slope(value);
                float gain = (1f + slope) * 0.5f;
                CurveKnots knots = Knots((black0, black1 - (gain * (black1 - black0)), slope), [(black1, 1f)]);
                return value >= 1f ? Forward(knots) : new ZoneCurve.Inverse(knots, black1, gain);
            }),
            new(s_identity, s_identity, s_identity, Forward(Knots((style.Pivot - (belowPivot * far), style.Pivot - (belowPivot * (1f - (end * (1f - far)))), end), [
                (style.Pivot - (belowPivot * near), contrast), (style.Pivot + (abovePivot * near), contrast), (style.Pivot + (abovePivot * far), end)])))];
        return zones.Filter(static zone => zone is not { Red: ZoneCurve.Identity, Green: ZoneCurve.Identity, Blue: ZoneCurve.Identity, Master: ZoneCurve.Identity }) switch {
            [] => None,
            var active => Some(ColorTransform.Of([new ColorTransform.Tone(style, active), new ColorTransform.Range(None, Some(((float)Half.MaxValue, (float)Half.MaxValue)))])),
        };
    }

    private static ToneZone Zone(GradingRgbmsw zone, Func<float, ZoneCurve> curve) {
        return new(Shaped(zone.Red), Shaped(zone.Green), Shaped(zone.Blue), Shaped(zone.Master));

        ZoneCurve Shaped(float value) => value is 1f ? s_identity : curve(value);
    }

    private static ZoneCurve Forward(CurveKnots knots) => knots.Slopes.All(static slope => slope is 1f) ? s_identity : new ZoneCurve.Forward(knots);

    private static float Slope(float value) => float.Max(float.Min(value, 2f - value), 0.01f);

    private static CurveKnots FauxCubic(float low, float high, float lowSlope, float highSlope)
        => Knots((low, low, lowSlope), [(low + ((high - low) * 0.5f), 2f - ((lowSlope + highSlope) * 0.5f)), (high, highSlope)]);

    private static CurveKnots Knots((float X, float Y, float Slope) first, Seq<(float X, float Slope)> rest)
        => rest.Scan(first, static (knot, next) => (next.X, knot.Y + ((knot.Slope + next.Slope) * (next.X - knot.X) * 0.5f), next.Slope)) switch {
            var knots => new([.. knots.Map(static knot => knot.X)], [.. knots.Map(static knot => knot.Y)], [.. knots.Map(static knot => knot.Slope)], None),
        };

    private static float Evaluate(CurveKnots knots, bool inverse, float t) {
        int found = (inverse ? knots.Y : knots.X).BinarySearch(t) switch { >= 0 and var knot => knot, var after => ~after - 1 };
        (int left, int right) = (int.Max(found, 0), int.Min(found + 1, knots.X.Length - 1));
        double curvature = left == right ? 0d : 0.5d * (knots.Slopes[right] - knots.Slopes[left]) / (knots.X[right] - knots.X[left]);
        return (float)(inverse
            ? knots.X[left] + FindRoots.Quadratic((double)knots.Y[left] - t, knots.Slopes[left], curvature).Item2.Real
            : Polynomial.Evaluate((double)t - knots.X[left], knots.Y[left], knots.Slopes[left], curvature));
    }
}
