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

public closed record ZoneCurve {
    public abstract float Evaluate(float t);

    private static (int Left, double Curvature) Segment(CurveKnots knots, ImmutableArray<float> axis, float t) {
        int found = axis.BinarySearch(t) switch { >= 0 and var knot => knot, var after => ~after - 1 };
        (int left, int right) = (int.Max(found, 0), int.Min(found + 1, knots.X.Length - 1));
        double curvature = left == right ? 0d : 0.5d * (knots.Slopes[right] - knots.Slopes[left]) / (knots.X[right] - knots.X[left]);
        return (left, curvature);
    }

    public sealed record Identity : ZoneCurve {
        public override float Evaluate(float t) => t;
    }

    public sealed record Forward(CurveKnots Knots) : ZoneCurve {
        public override float Evaluate(float t) {
            (int left, double curvature) = Segment(Knots, Knots.X, t);
            return (float)Polynomial.Evaluate((double)t - Knots.X[left], Knots.Y[left], Knots.Slopes[left], curvature);
        }
    }

    public sealed record Inverse(CurveKnots Knots, float Anchor, float Gain) : ZoneCurve {
        public override float Evaluate(float t) {
            float at = (t - Anchor) * Gain + Anchor;
            (int left, double curvature) = Segment(Knots, Knots.Y, at);
            double delta = (double)at - Knots.Y[left];
            double slope = Knots.Slopes[left];
            double x = curvature is 0d ? delta / slope
                : slope is 0d ? FindRoots.Quadratic(-delta, 0d, curvature).Item1.Real
                : FindRoots.Quadratic(-delta, slope, curvature).Item2.Real;
            return (float)((Knots.X[left] + x - Anchor) / Gain + Anchor);
        }
    }

    public sealed record Tailed(Inverse Below, float Start, float Quadratic, float Linear, float Constant) : ZoneCurve {
        public override float Evaluate(float t) => t < Start ? Below.Evaluate(t) : float.FusedMultiplyAdd(t, float.FusedMultiplyAdd(t, Quadratic, Linear), Constant);
    }
}

public sealed record ToneZone(ZoneCurve Red, ZoneCurve Green, ZoneCurve Blue, ZoneCurve Master);

public sealed record GradingTone(GradingRgbmsw Blacks, GradingRgbmsw Shadows, GradingRgbmsw Midtones, GradingRgbmsw Highlights, GradingRgbmsw Whites, float SContrast = 1f) {
    private static readonly ZoneCurve s_identity = new ZoneCurve.Identity();

    public static GradingTone Neutral(GradingStyle style)
        => style.Switch(
            log: static () => new GradingTone(new(0.4f, 0.4f), new(0.5f, 0f), new(0.4f, 0.6f), new(0.3f, 1f), new(0.4f, 0.5f)),
            linear: static () => new GradingTone(new(0f, 4f), new(2f, -7f), new(0f, 8f), new(-2f, 9f), new(0f, 8f)),
            video: static () => new GradingTone(new(0.4f, 0.4f), new(0.6f, 0f), new(0.4f, 0.7f), new(0.2f, 1f), new(0.5f, 0.5f)));

    public Option<ColorTransform> Graded(GradingStyle style) {
        ToneZone highlights = Zone(Highlights, value => {
            CurveKnots knots = FauxCubic(float.Min(Highlights.Start, Highlights.Width - 0.01f), Highlights.Width, 1f, Slope(value));
            return value >= 1f ? new ZoneCurve.Forward(knots) : new ZoneCurve.Inverse(knots, 0f, 1f);
        });
        ToneZone shadows = Zone(Shadows, value => {
            CurveKnots knots = FauxCubic(Shadows.Width, float.Max(Shadows.Start, Shadows.Width + 0.01f), Slope(value), 1f);
            return value <= 1f ? new ZoneCurve.Forward(knots) : new ZoneCurve.Inverse(knots, 0f, 1f);
        });
        float white0 = highlights.Master.Evaluate(Whites.Start);
        float white1 = highlights.Master.Evaluate(Whites.Start + Whites.Width);
        float black0 = shadows.Master.Evaluate(Blacks.Start - Blacks.Width);
        float black1 = shadows.Master.Evaluate(Blacks.Start);
        float width = float.Clamp(Midtones.Width, 0.01f, (style.Top - style.Bottom) * 0.95f);
        float center = float.Clamp(Midtones.Start, style.Bottom + width * 0.51f, style.Top - width * 0.51f);
        float balance = (center - width * 0.25f - style.Bottom) / (style.Top - center - width * 0.25f);
        float contrast = SContrast > 1f ? 1f / (1.8125f - 0.8125f * float.Min(SContrast, 1.99f)) : 0.28125f + 0.71875f * float.Max(SContrast, 0.01f);
        float near = 0.25f / contrast;
        float far = float.Max(2f / (contrast + 1f) - near, 0.3f + 0.7f * near);
        float end = (1.75f - contrast * far) / (2f - near - far);
        (float belowPivot, float abovePivot) = (style.Pivot - style.Bottom, style.ContrastTop - style.Pivot);
        Seq<ToneZone> zones = [
            Zone(Midtones, value => {
                float lean = 0.9f * (float.Clamp(value, 0.01f, 1.99f) - 1f);
                return Forward(Knots((style.Bottom, style.Bottom, 1f), [
                    (center - width * 0.5f, 1f + 0.4f * lean * float.Min(1f, 1f / balance)), (center - width * 0.25f, 1f + lean),
                    (center + width * 0.25f, 1f - lean), (center + width * 0.5f, 1f - 0.4f * lean * float.Min(1f, balance)), (style.Top, 1f)]));
            }),
            highlights,
            Zone(Whites, value => {
                float slope = Slope(value);
                CurveKnots knots = Knots((white0, white0, 1f), [(white1, slope)]);
                return value <= 1f ? Forward(knots) : Tailed(knots, slope);
            }),
            shadows,
            Zone(Blacks, value => {
                float slope = Slope(value);
                float gain = (1f + slope) * 0.5f;
                CurveKnots knots = Knots((black0, black1 - gain * (black1 - black0), slope), [(black1, 1f)]);
                return value >= 1f ? Forward(knots) : new ZoneCurve.Inverse(knots, black1, gain);
            }),
            new(s_identity, s_identity, s_identity, SContrast is 1f ? s_identity : Forward(Knots((style.Pivot - belowPivot * far, style.Pivot - belowPivot * (1f - end * (1f - far)), end), [
                (style.Pivot - belowPivot * near, contrast), (style.Pivot + abovePivot * near, contrast), (style.Pivot + abovePivot * far, end)])))];
        return zones.Filter(static zone => zone is not { Red: ZoneCurve.Identity, Green: ZoneCurve.Identity, Blue: ZoneCurve.Identity, Master: ZoneCurve.Identity }) switch {
            [] => None,
            var active => Some(ColorTransform.Of([new ColorTransform.Tone(style, active), new ColorTransform.Range(None, Some(((float)Half.MaxValue, (float)Half.MaxValue)))])),
        };

        ZoneCurve.Tailed Tailed(CurveKnots knots, float slope) {
            float gain = (1f + slope) * 0.5f;
            float quadratic = 0.5f * (1f - slope) / (slope * (0.01f + 0.99f * slope) * (white1 - white0));
            float linear = 1f / slope - 2f * quadratic * white1;
            return new(new ZoneCurve.Inverse(knots, white0, gain), white1, quadratic, linear,
                (white1 - white0) / gain + white0 - white1 * (linear + quadratic * white1));
        }
    }

    private static ToneZone Zone(GradingRgbmsw zone, Func<float, ZoneCurve> curve) {
        return (zone.Red, zone.Green, zone.Blue, zone.Master) switch {
            (1f, 1f, 1f, 1f) => new(s_identity, s_identity, s_identity, s_identity),
            _ => Channels(),
        };

        ToneZone Channels() {
            HashMap<float, ZoneCurve> curves = toHashMap(
                Seq(zone.Red, zone.Green, zone.Blue, zone.Master).Distinct().Map(value => (value, value is 1f ? s_identity : curve(value))));
            return new(curves[zone.Red], curves[zone.Green], curves[zone.Blue], curves[zone.Master]);
        }
    }

    private static ZoneCurve Forward(CurveKnots knots) => knots.Slopes.All(static slope => slope is 1f) ? s_identity : new ZoneCurve.Forward(knots);

    private static float Slope(float value) => float.Max(float.Min(value, 2f - value), 0.01f);

    private static CurveKnots FauxCubic(float low, float high, float lowSlope, float highSlope)
        => Knots((low, low, lowSlope), [(float.Lerp(low, high, 0.5f), 2f - (lowSlope + highSlope) * 0.5f), (high, highSlope)]);

    private static CurveKnots Knots((float X, float Y, float Slope) first, Seq<(float X, float Slope)> rest) {
        Seq<(float X, float Y, float Slope)> knots = rest.Scan(first, static (knot, next) => (next.X, knot.Y + (knot.Slope + next.Slope) * (next.X - knot.X) * 0.5f, next.Slope));
        return new([.. knots.Map(static knot => knot.X)], [.. knots.Map(static knot => knot.Y)], [.. knots.Map(static knot => knot.Slope)], None);
    }
}
