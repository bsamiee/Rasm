using System.Numerics;
using MathNet.Numerics.Interpolation;
using Rasm.Imaging.Color;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CurveKnots(ImmutableArray<float> X, ImmutableArray<float> Y, ImmutableArray<float> Slopes, Option<float> Period);

[ComplexValueObject(SkipToString = true, ConstructorAccessModifier = AccessModifier.Internal)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class PointCurve {
    public Seq<Vector2> Points { get; }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref Seq<Vector2> points)
        => validationError = points.Count >= 2 && points.ForAll(static point => Vector2.AllWhereAllBitsSet(Vector2.IsFinite(point))) && points.Zip(points.Tail).ForAll(static pair => pair.First.X < pair.Second.X)
            ? null
            : Fault.Of(ImagingReason.Degenerate, points);
}

public sealed record GradingRgbCurve(PointCurve Red, PointCurve Green, PointCurve Blue, PointCurve Master) {
    public static GradingRgbCurve Neutral(GradingStyle style) {
        PointCurve diagonal = HueCurveKind.LumLum.Neutral(style);
        return new(diagonal, diagonal, diagonal, diagonal);
    }

    public Option<ColorTransform> Graded(GradingStyle style, float preserveHue)
        => Seq(Red, Green, Blue, Master).ForAll(HueCurveKind.LumLum.IsIdentity) ? None : Some<ColorTransform>(new ColorTransform.RgbCurve(
            style, HueCurveKind.LumLum.Fit(Red), HueCurveKind.LumLum.Fit(Green), HueCurveKind.LumLum.Fit(Blue), HueCurveKind.LumLum.Fit(Master), preserveHue));
}

[SmartEnum<string>]
public sealed partial class HueCurveKind {
    public static readonly HueCurveKind HueHue = Hue("hue-hue", 1f, 0f);
    public static readonly HueCurveKind HueSat = Hue("hue-sat", 0f, 1f);
    public static readonly HueCurveKind HueLum = Hue("hue-lum", 0f, 1f);
    public static readonly HueCurveKind LumSat = Luminance("lum-sat", 0f, 1f);
    public static readonly HueCurveKind SatSat = Saturation("sat-sat", 1f, 0f);
    public static readonly HueCurveKind LumLum = Luminance("lum-lum", 1f, 0f);
    public static readonly HueCurveKind SatLum = Saturation("sat-lum", 0f, 1f);
    public static readonly HueCurveKind HueFx = Hue("hue-fx", 0f, 0f);

    private readonly bool _periodic;
    private readonly Func<GradingStyle, Seq<float>> _inputs;
    private readonly float _slope;
    private readonly float _level;

    internal PointCurve Neutral(GradingStyle style) => new(_inputs(style).Map(x => new Vector2(x, _slope * x + _level)));

    internal bool IsIdentity(PointCurve curve) => curve.Points.ForAll(point => point.Y == _slope * point.X + _level);

    internal CurveKnots Fit(PointCurve curve) {
        double Turns(double x) => _periodic ? double.Floor(x) : 0d;
        Seq<(double X, double Y)> points = toSeq(curve.Points
            .Map(point => (X: point.X - Turns(point.X), Y: point.Y - _slope * Turns(point.X)))
            .DistinctBy(static point => point.X)
            .OrderBy(static point => point.X));
        Seq<(double X, double Y)> knots = _periodic ? [(points[^1].X - 1d, points[^1].Y - _slope), .. points, (points[0].X + 1d, points[0].Y + _slope)] : points;
        (double[] xs, double[] ys) = ([.. knots.Map(static knot => knot.X)], [.. knots.Map(static knot => knot.Y)]);
        IInterpolation spline = xs.Length > 2 ? CubicSpline.InterpolatePchipSorted(xs, ys) : LinearSpline.InterpolateSorted(xs, ys);
        return new([.. xs.Select(static x => (float)x)], [.. ys.Select(static y => (float)y)], [.. xs.Select(x => (float)spline.Differentiate(x - Turns(x)))], _periodic ? Some(_slope) : None);
    }

    private static HueCurveKind Hue(string key, float slope, float level) => new(key, periodic: true, static _ => toSeq(Range(0, 6)).Map(static sixth => sixth / 6f), slope, level);

    private static HueCurveKind Saturation(string key, float slope, float level) => new(key, periodic: false, static _ => Seq(0f, 0.5f, 1f), slope, level);

    private static HueCurveKind Luminance(string key, float slope, float level)
        => new(key, periodic: false, static style => Seq(style.Low, float.Lerp(style.Low, style.High, 0.5f), style.High), slope, level);
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class GradingHueCurve {
    public HashMap<HueCurveKind, PointCurve> Curves { get; }

    public static GradingHueCurve Neutral(GradingStyle style) => new(toHashMap(HueCurveKind.Items.Select(kind => (kind, kind.Neutral(style)))));

    public Option<ColorTransform> Graded(GradingStyle style, Gamut working)
        => Curves.Filter(static (kind, curve) => !kind.IsIdentity(curve)) switch {
            { IsEmpty: true } => None,
            var shaped => Some<ColorTransform>(new ColorTransform.HueCurve(style, working, shaped.Map(static (kind, curve) => kind.Fit(curve)))),
        };

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref HashMap<HueCurveKind, PointCurve> curves)
        => validationError = toSeq(HueCurveKind.Items.Except(curves.Keys)) switch { [] => null, var missing => Fault.Of(ImagingReason.Missing, missing) };
}
