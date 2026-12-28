using System.Linq.Expressions;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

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
            double root = double.Sqrt(double.Max(0d, double.FusedMultiplyAdd(4d * curvature, delta, slope * slope)));
            double divisor = slope + root;
            double x = divisor is 0d ? 0d : 2d * delta / divisor;
            return (float)((Knots.X[left] + x - Anchor) / Gain + Anchor);
        }
    }

    public sealed record Tailed(Inverse Below, float Start, float Quadratic, float Linear, float Constant) : ZoneCurve {
        public override float Evaluate(float t) => t < Start ? Below.Evaluate(t) : float.FusedMultiplyAdd(t, float.FusedMultiplyAdd(t, Quadratic, Linear), Constant);
    }

    public abstract float Evaluate(float t);

    private static (int Left, double Curvature) Segment(CurveKnots knots, Arr<float> axis, float t) {
        int found = axis.AsSpan().BinarySearch(t) switch { >= 0 and var knot => knot, var after => ~after - 1 };
        (int left, int right) = (int.Max(found, 0), int.Min(found + 1, knots.X.Length - 1));
        double curvature = left == right ? 0d : 0.5d * (knots.Slopes[right] - knots.Slopes[left]) / (knots.X[right] - knots.X[left]);
        return (left, curvature);
    }
}

public sealed record ToneZone(ZoneCurve Red, ZoneCurve Green, ZoneCurve Blue, ZoneCurve Master);

public sealed record GradingTone(GradingRgbmsw Blacks, GradingRgbmsw Shadows, GradingRgbmsw Midtones, GradingRgbmsw Highlights, GradingRgbmsw Whites, float SContrast = 1f) {
    private static readonly ZoneCurve s_identity = new ZoneCurve.Identity();
    private static readonly ToneZone s_neutral = new(s_identity, s_identity, s_identity, s_identity);

    public static GradingTone Neutral(GradingStyle style)
        => style.Switch(
            log: static () => new GradingTone(new(0.4f, 0.4f), new(0.5f, 0f), new(0.4f, 0.6f), new(0.3f, 1f), new(0.4f, 0.5f)),
            linear: static () => new GradingTone(new(0f, 4f), new(2f, -7f), new(0f, 8f), new(-2f, 9f), new(0f, 8f)),
            video: static () => new GradingTone(new(0.4f, 0.4f), new(0.6f, 0f), new(0.4f, 0.7f), new(0.2f, 1f), new(0.5f, 0.5f)));

    public Option<ColorTransform> Graded(GradingStyle style) {
        ToneZone highlights = Bend(Highlights, towardsWhite: true);
        ToneZone shadows = Bend(Shadows, towardsWhite: false);
        float white0 = highlights.Master.Evaluate(Whites.Start);
        float white1 = highlights.Master.Evaluate(Whites.Start + Width(Whites.Width));
        float black0 = shadows.Master.Evaluate(Blacks.Start - Width(Blacks.Width));
        float black1 = shadows.Master.Evaluate(Blacks.Start);
        float width = float.Min(Width(Midtones.Width), (style.Top - style.Bottom) * 0.95f);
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
        return zones.Filter(static zone => zone != s_neutral) switch {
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

    private static ToneZone Bend(GradingRgbmsw zone, bool towardsWhite)
        => Zone(zone, value => {
            float slope = Slope(value);
            CurveKnots knots = towardsWhite ? FauxCubic(float.Min(zone.Start, zone.Width - 0.01f), zone.Width, 1f, slope)
                : FauxCubic(zone.Width, float.Max(zone.Start, zone.Width + 0.01f), slope, 1f);
            return (towardsWhite ? value >= 1f : value <= 1f) ? new ZoneCurve.Forward(knots) : new ZoneCurve.Inverse(knots, 0f, 1f);
        });

    private static ToneZone Zone(GradingRgbmsw zone, Func<float, ZoneCurve> curve) {
        return (zone.Red, zone.Green, zone.Blue, zone.Master) is (1f, 1f, 1f, 1f) ? s_neutral : Build();

        ToneZone Build() {
            HashMap<float, ZoneCurve> curves = toHashMap(Seq(zone.Red, zone.Green, zone.Blue, zone.Master).Distinct().Map(value => (value, value is 1f ? s_identity : curve(value))));
            return new(curves[zone.Red], curves[zone.Green], curves[zone.Blue], curves[zone.Master]);
        }
    }

    private static ZoneCurve Forward(CurveKnots knots) => knots.Slopes.All(static slope => slope is 1f) ? s_identity : new ZoneCurve.Forward(knots);

    private static float Slope(float value) => float.Max(float.Min(value, 2f - value), 0.01f);

    private static float Width(float value) => float.Max(value, 0.01f);

    private static CurveKnots FauxCubic(float low, float high, float lowSlope, float highSlope)
        => Knots((low, low, lowSlope), [(float.Lerp(low, high, 0.5f), 2f - (lowSlope + highSlope) * 0.5f), (high, highSlope)]);

    private static CurveKnots Knots((float X, float Y, float Slope) first, Seq<(float X, float Slope)> rest) {
        Seq<(float X, float Y, float Slope)> knots = rest.Scan(first, static (knot, next) => (next.X, knot.Y + (knot.Slope + next.Slope) * (next.X - knot.X) * 0.5f, next.Slope));
        return new([.. knots.Map(static knot => knot.X)], [.. knots.Map(static knot => knot.Y)], [.. knots.Map(static knot => knot.Slope)], None);
    }
}

public sealed record ToneZones(GradingTone Zones) : IEffect<ToneZones>, IDomains<ToneZones> {
    public static ToneZones Default { get; } = new(GradingTone.Neutral(GradingStyle.Linear));

    public static Seq<DomainRule<ToneZones>> Domains { get; } = [
        .. Seq<Expression<Func<ToneZones, GradingRgbmsw>>>(
                static state => state.Zones.Blacks, static state => state.Zones.Shadows, static state => state.Zones.Midtones,
                static state => state.Zones.Highlights, static state => state.Zones.Whites)
            .Bind(static zone =>
                DomainRule.Each(zone, static _ => Scale.Free.Within(0.01d, 1.99d),
                    static channel => channel.Red, static channel => channel.Green, static channel => channel.Blue, static channel => channel.Master)
                + DomainRule.Each(zone, static _ => Scale.Free.Within(-10d, 10d), static channel => channel.Start, static channel => channel.Width)),
        DomainRule.Of(static (ToneZones state) => state.Zones.SContrast, static _ => Scale.Free.Within(0.01d, 1.99d) with { Usual = Some((0.5d, 1.5d)) }),
    ];

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, Zones.Graded(GradingStyle.Linear));
}
