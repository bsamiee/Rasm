using System.Numerics;
using MathNet.Numerics.Interpolation;
using Rasm.Imaging.Color;
using SuperLinq;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CurveKnots(ImmutableArray<float> X, ImmutableArray<float> Y, ImmutableArray<float> Slopes, Option<float> Period);

[ComplexValueObject(SkipToString = true)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class PointCurve {
    public Seq<Vector2> Points { get; }

    public CurveKnots Fit(Option<float> period = default) =>
        period.Match(
            Some: turn => toSeq(Points.Map(point => point - (float.Floor(point.X) * new Vector2(1f, turn))).DistinctBy(static point => point.X).OrderBy(static point => point.X)) switch {
                var turned => Knots([turned[^1] - new Vector2(1f, turn), .. turned, turned[0] + new Vector2(1f, turn)], turn),
            },
            None: () => Knots(Points, None));

    public static Fin<PointCurve> Validated(Seq<Vector2> points) => TryCreate(points, out PointCurve? curve, out Fault<ImagingReason>? fault) ? curve : fault;

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref Seq<Vector2> points) =>
        validationError = points.Count >= 2 && points.Zip(points.Tail).ForAll(static pair => pair.First.X < pair.Second.X) ? null : Fault.Of(ImagingReason.Degenerate, points);

    private static CurveKnots Knots(Seq<Vector2> points, Option<float> period) {
        (double[] xs, double[] ys) = (points.Map(static point => (double)point.X).ToArray(), points.Map(static point => (double)point.Y).ToArray());
        IInterpolation spline = xs.Length > 2 ? CubicSpline.InterpolatePchipSorted(xs, ys) : LinearSpline.InterpolateSorted(xs, ys);
        return new([.. points.Map(static point => point.X)], [.. points.Map(static point => point.Y)], [.. xs.Select(x => (float)spline.Differentiate(x))], period);
    }
}

public sealed record GradingRgbCurve(PointCurve Red, PointCurve Green, PointCurve Blue, PointCurve Master) {
    public static GradingRgbCurve Neutral(GradingStyle style) => HueCurveKind.LumLum.Neutral(style) switch { var diagonal => new(diagonal, diagonal, diagonal, diagonal) };

    public Option<ColorTransform> Graded(GradingStyle style, float preserveHue) =>
        this == Neutral(style) ? None : Some<ColorTransform>(new ColorTransform.RgbCurve(style, Red.Fit(), Green.Fit(), Blue.Fit(), Master.Fit(), preserveHue));
}

[SmartEnum<string>]
public sealed partial class HueCurveKind {
    public static readonly HueCurveKind HueHue = new("hue-hue", 0, 1f, 0f);
    public static readonly HueCurveKind HueSat = new("hue-sat", 0, 0f, 1f);
    public static readonly HueCurveKind HueLum = new("hue-lum", 0, 0f, 1f);
    public static readonly HueCurveKind LumSat = new("lum-sat", 2, 0f, 1f);
    public static readonly HueCurveKind SatSat = new("sat-sat", 1, 1f, 0f);
    public static readonly HueCurveKind LumLum = new("lum-lum", 2, 1f, 0f);
    public static readonly HueCurveKind SatLum = new("sat-lum", 1, 0f, 1f);
    public static readonly HueCurveKind HueFx = new("hue-fx", 0, 0f, 0f);

    private readonly int input;
    private readonly float slope;
    private readonly float level;

    public PointCurve Neutral(GradingStyle style) =>
        PointCurve.Validated((input switch { 0 => toSeq(Range(0, 6)).Map(static sixth => sixth / 6f), 1 => Seq(0f, 0.5f, 1f), _ => Seq(style.Low, (style.Low + style.High) * 0.5f, style.High) })
            .Map(x => new Vector2(x, (slope * x) + level))).ThrowIfFail();

    public CurveKnots Fit(PointCurve curve) => curve.Fit(input is 0 ? Some(slope) : None);
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class GradingHueCurve {
    public HashMap<HueCurveKind, PointCurve> Curves { get; }

    public static GradingHueCurve Neutral(GradingStyle style) => new(toHashMap(HueCurveKind.Items.Select(kind => (kind, kind.Neutral(style)))));

    public GradingHueCurve With(HueCurveKind kind, PointCurve curve) => new(Curves.SetItem(kind, curve));

    public Option<ColorTransform> Graded(GradingStyle style, Gamut working) =>
        this == Neutral(style) ? None : Some<ColorTransform>(new ColorTransform.HueCurve(style, working.Luminance, Curves.Map(static (kind, curve) => kind.Fit(curve))));

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref HashMap<HueCurveKind, PointCurve> curves) =>
        validationError = toSeq(HueCurveKind.Items.Except(curves.Keys)) switch { [] => null, var missing => Fault.Of(ImagingReason.Missing, missing) };
}
