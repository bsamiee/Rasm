using System.Numerics;
using MathNet.Numerics.Interpolation;
using MathNet.Numerics.RootFinding;
using Rasm.Imaging.Color;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GradingStyle {
    private const float LinearShift = -0.000157849851665374f;
    private const float LinearBreak = 0.0041318374739483946f;

    public static readonly GradingStyle Log = new(
        "log", top: 1f, contrastTop: 1f, bottom: 0f, pivot: 0.4f, low: 0f, high: 1f, saturationScale: 4f, encoding: None,
        tone: new GradingTone(GradingRgbmsw.Neutral(0.4f, 0.4f), GradingRgbmsw.Neutral(0.5f, 0f), GradingRgbmsw.Neutral(0.4f, 0.6f), GradingRgbmsw.Neutral(0.3f, 1f), GradingRgbmsw.Neutral(0.4f, 0.5f)));
    public static readonly GradingStyle Linear = new(
        "linear", top: 7.5f, contrastTop: 6.5f, bottom: -5.5f, pivot: 0f, low: -7f, high: 7f, saturationScale: 1.4f,
        encoding: Some(LogCurve.Of(2f, Vector3.One, new(-float.Log2(Metering.MiddleGray + LinearShift)), Vector3.One, new(LinearShift), new(LinearBreak))),
        tone: new GradingTone(GradingRgbmsw.Neutral(0f, 4f), GradingRgbmsw.Neutral(2f, -7f), GradingRgbmsw.Neutral(0f, 8f), GradingRgbmsw.Neutral(-2f, 9f), GradingRgbmsw.Neutral(0f, 8f)));
    public static readonly GradingStyle Video = new(
        "video", top: 1f, contrastTop: 1f, bottom: 0f, pivot: 0.4f, low: 0f, high: 1f, saturationScale: 1.25f, encoding: None,
        tone: new GradingTone(GradingRgbmsw.Neutral(0.4f, 0.4f), GradingRgbmsw.Neutral(0.6f, 0f), GradingRgbmsw.Neutral(0.4f, 0.7f), GradingRgbmsw.Neutral(0.2f, 1f), GradingRgbmsw.Neutral(0.5f, 0.5f)));

    internal float Top { get; }
    internal float ContrastTop { get; }
    internal float Bottom { get; }
    internal float Pivot { get; }
    internal float Low { get; }
    internal float High { get; }
    public float SaturationScale { get; }
    public Option<LogCurve> Encoding { get; }
    internal GradingTone Tone { get; }
}

public sealed record GradingRgbmsw(float Red, float Green, float Blue, float Master, float Start, float Width) {
    internal Option<GradingRgbmsw> Active => this is { Red: 1f, Green: 1f, Blue: 1f, Master: 1f } ? None : Some(this);

    public static GradingRgbmsw Neutral(float start, float width) => new(1f, 1f, 1f, 1f, start, width);
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ZoneCurve {
    public sealed record Kept : ZoneCurve;

    public sealed record Forward(CurveKnots Knots) : ZoneCurve;

    public sealed record Inverse(CurveKnots Knots, float Anchor, float Gain) : ZoneCurve;

    public sealed record Tailed(Inverse Below, float Start, float Quadratic, float Linear, float Constant) : ZoneCurve;
}

public sealed record ToneZone(ZoneCurve Red, ZoneCurve Green, ZoneCurve Blue, ZoneCurve Master);

public sealed record GradingTone(GradingRgbmsw Blacks, GradingRgbmsw Shadows, GradingRgbmsw Midtones, GradingRgbmsw Highlights, GradingRgbmsw Whites, float SContrast = 1f) {
    private static readonly ZoneCurve Kept = new ZoneCurve.Kept();

    public static GradingTone Neutral(GradingStyle style) => style.Tone;

    public Fin<Option<ColorTransform>> Graded(GradingStyle style) {
        (float highlightStart, float shadowStart) = (float.Min(Highlights.Start, Highlights.Width - 0.01f), float.Max(Shadows.Start, Shadows.Width + 0.01f));
        Func<float, CurveKnots> highlight = slope => Bend(highlightStart, Highlights.Width, 1f, slope);
        Func<float, CurveKnots> shadow = slope => Bend(Shadows.Width, shadowStart, slope, 1f);
        return
            from whites in Anchored(Whites, Through(2f - Highlights.Master, highlight, Whites.Start), Through(2f - Highlights.Master, highlight, Whites.Start + Whites.Width), White)
            from blacks in Anchored(Blacks, Through(Shadows.Master, shadow, Blacks.Start - Blacks.Width), Through(Shadows.Master, shadow, Blacks.Start), Black)
            let zones = toSeq([
                Midtones.Active.Map(zone => Zone(zone, value => Middle(style, value, zone.Start, zone.Width))),
                Highlights.Active.Map(zone => Zone(zone, value => Bent(2f - value, highlight))),
                whites,
                Shadows.Active.Map(zone => Zone(zone, value => Bent(value, shadow))),
                blacks,
                SContrast is 1f ? None : Contrasted(style, SContrast) switch { var contrast => Some(new ToneZone(contrast, contrast, contrast, Kept)) }]).Somes()
            select zones.IsEmpty ? Option<ColorTransform>.None : Some<ColorTransform>(new ColorTransform.Tone(style, zones));
    }

    private static ToneZone Zone(GradingRgbmsw zone, Func<float, ZoneCurve> curve) => new(curve(zone.Red), curve(zone.Green), curve(zone.Blue), curve(zone.Master));

    private static Fin<Option<ToneZone>> Anchored(GradingRgbmsw zone, Fin<float> start, Fin<float> end, Func<float, float, float, ZoneCurve> curve) =>
        zone.Active.Traverse(active => (start, end).Apply((x0, x1) => Zone(active, value => curve(x0, x1, value))).As()).As();

    private static ZoneCurve Bent(float value, Func<float, CurveKnots> knots) =>
        value switch {
            1f => Kept,
            < 1f => new ZoneCurve.Forward(knots(float.Max(value, 0.01f))),
            _ => new ZoneCurve.Inverse(knots(float.Max(2f - value, 0.01f)), 0f, 1f),
        };

    private static Fin<float> Through(float value, Func<float, CurveKnots> knots, float t) =>
        value switch {
            1f => t,
            < 1f => (float)Interpolant(knots(float.Max(value, 0.01f))).Interpolate(t),
            _ => Inverted(knots(float.Max(2f - value, 0.01f)), t),
        };

    private static ZoneCurve Middle(GradingStyle style, float value, float start, float width) {
        (float lean, float span) = ((float.Clamp(value, 0.01f, 1.99f) - 1f) * 0.9f, float.Clamp(width, 0.01f, (style.Top - style.Bottom) * 0.95f));
        float center = float.Clamp(start, style.Bottom + (span * 0.51f), style.Top - (span * 0.51f));
        (float x0, float x1, float x2, float x3, float x4, float x5) = (style.Bottom, center - (span * 0.5f), center - (span * 0.25f), center + (span * 0.25f), center + (span * 0.5f), style.Top);
        (float m1, float m2, float m3, float m4) = (1f + (lean * 0.4f), 1f + lean, 1f - lean, 1f - (lean * 0.4f));
        (float low, float high) = center <= (x5 + x0) * 0.5f
            ? (m1, (((x1 - x0) * (m1 - 1f) * 0.5f) + ((x2 - x1) * (m1 - 1f + ((m2 - m1) * 0.5f))) + ((center - x2) * (m2 - 1f) * 0.5f)
                - (0.5f * (x5 - x4)) + ((x4 - x3) * ((0.5f * m3) - 1f)) + ((x3 - center) * (m3 - 1f) * 0.5f)) / (-0.5f * (x5 - x3)))
            : ((((x5 - x4) * (m4 - 1f) * 0.5f) + ((x4 - x3) * (m4 - 1f + ((m3 - m4) * 0.5f))) + ((x3 - center) * (m3 - 1f) * 0.5f)
                - (0.5f * (x1 - x0)) + ((x2 - x1) * ((0.5f * m2) - 1f)) + ((center - x2) * (m2 - 1f) * 0.5f)) / (-0.5f * (x2 - x0)), m4);
        return lean is 0f ? Kept : new ZoneCurve.Forward(Knots((x0, x0, 1f), [(x1, low), (x2, m2), (x3, m3), (x4, high), (x5, 1f)]));
    }

    private static ZoneCurve White(float x0, float x1, float value) =>
        value switch {
            1f => Kept,
            < 1f => new ZoneCurve.Forward(Knots((x0, x0, 1f), [(x1, float.Max(value, 0.01f))])),
            _ => float.Max(2f - value, 0.01f) switch { var slope => Tail(Knots((x0, x0, 1f), [(x1, slope)]), x0, x1, slope) },
        };

    private static ZoneCurve.Tailed Tail(CurveKnots knots, float x0, float x1, float slope) {
        (float xd, float gain) = (x0 + ((x1 - x0) * 0.99f), (1f + slope) * 0.5f);
        float a = 0.5f * ((1f / slope) - (1f / (1f + ((xd - x0) * (slope - 1f) / (x1 - x0))))) / (x1 - xd);
        float b = (1f / slope) - (2f * a * x1);
        return new ZoneCurve.Tailed(new ZoneCurve.Inverse(knots, x0, gain), x1, a, b, ((x1 - x0) / gain) + x0 - (b * x1) - (a * x1 * x1));
    }

    private static ZoneCurve Black(float x0, float x1, float value) =>
        value switch {
            1f => Kept,
            > 1f => float.Max(2f - value, 0.01f) switch { var slope => new ZoneCurve.Forward(Knots((x0, x1 - ((1f + slope) * 0.5f * (x1 - x0)), slope), [(x1, 1f)])) },
            _ => float.Max(value, 0.01f) switch { var slope => ((1f + slope) * 0.5f) switch { var gain => new ZoneCurve.Inverse(Knots((x0, x1 - (gain * (x1 - x0)), slope), [(x1, 1f)]), x1, gain) } },
        };

    private static ZoneCurve.Forward Contrasted(GradingStyle style, float contrast) {
        float slope = contrast > 1f ? 1f / (1.8125f - (0.8125f * float.Min(contrast, 1.99f))) : 0.28125f + (0.71875f * float.Max(contrast, 0.01f));
        ((float X1, float X2, float Slope) low, (float X1, float X2, float Slope) high) = (Upper(style.Pivot, (2f * style.Pivot) - style.Bottom, slope), Upper(style.Pivot, style.ContrastTop, slope));
        (float x1, float x2) = ((2f * style.Pivot) - low.X2, (2f * style.Pivot) - low.X1);
        return new ZoneCurve.Forward(Knots((x1, style.Pivot - ((style.Pivot - style.Bottom) * 0.25f) - ((low.Slope + slope) * (x2 - x1) * 0.5f), low.Slope), [(x2, slope), (high.X1, slope), (high.X2, high.Slope)]));
    }

    private static (float X1, float X2, float Slope) Upper(float pivot, float top, float slope) =>
        (pivot + ((top - pivot) * 0.25f), pivot + ((top - pivot) * 0.25f / slope)) switch {
            var (y0, x0) => ((2f * (top - y0 - (top / slope) + (slope * x0)) / (slope - (1f / slope))) - x0, (top - x0) * 0.3f) switch {
                var (x2, _) when x2 > top => (x2 + x0 - top, top, 1f / slope),
                var (x2, least) when x2 - x0 >= least => (x0, x2, 1f / slope),
                var (_, least) => (x0, x0 + least, (top - y0 + (slope * x0) - ((x0 + (least * 0.5f)) * slope)) / (top - x0 - (least * 0.5f))),
            },
        };

    private static CurveKnots Knots((float X, float Y, float M) first, Seq<(float X, float M)> rest) =>
        rest.Scan(first, static (knot, next) => (next.X, knot.Y + ((knot.M + next.M) * (next.X - knot.X) * 0.5f), next.M)) switch {
            var knots => new([.. knots.Map(static knot => knot.X)], [.. knots.Map(static knot => knot.Y)], [.. knots.Map(static knot => knot.M)], None),
        };

    private static CurveKnots Bend(float low, float high, float lowSlope, float highSlope) =>
        Knots((low, low, lowSlope), [(low + ((high - low) * 0.5f), 2f - ((lowSlope + highSlope) * 0.5f)), (high, highSlope)]);

    private static CubicSpline Interpolant(CurveKnots knots) =>
        CubicSpline.InterpolateHermiteSorted(
            [knots.X[0] - 1d, .. knots.X.Select(static x => (double)x), knots.X[^1] + 1d],
            [(double)knots.Y[0] - knots.Slopes[0], .. knots.Y.Select(static y => (double)y), (double)knots.Y[^1] + knots.Slopes[^1]],
            [knots.Slopes[0], .. knots.Slopes.Select(static slope => (double)slope), knots.Slopes[^1]]);

    private static Fin<float> Inverted(CurveKnots knots, float t) {
        CubicSpline spline = Interpolant(knots);
        double Margin(double x) => spline.Interpolate(x) - t;
        (double lower, double upper) = (knots.X[0], knots.X[^1]);
        return lower < upper && double.IsFinite(Margin(lower)) && double.IsFinite(Margin(upper))
            && ZeroCrossingBracketing.Expand(Margin, ref lower, ref upper) && Brent.TryFindRoot(Margin, lower, upper, accuracy: 1e-10, maxIterations: 100, out double root)
            ? (float)root
            : Fault.Of(ImagingReason.Range, (knots, t));
    }
}
