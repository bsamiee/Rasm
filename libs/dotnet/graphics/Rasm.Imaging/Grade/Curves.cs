using System.Numerics;
using MathNet.Numerics.Interpolation;
using Rasm.Imaging.Color;
using Rasm.UI.Editing.Values;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CurveKnots(ImmutableArray<float> X, ImmutableArray<float> Y, ImmutableArray<float> Slopes, Option<float> Period);

public sealed record CurveFrame(Vector2 Low, Vector2 High);

public sealed record GradingRgbCurve(ToneCurve Red, ToneCurve Green, ToneCurve Blue, ToneCurve Master) {
    public Option<CurveFrame> Frame { get; init; }

    public static GradingRgbCurve Neutral(GradingStyle style) {
        ToneCurve diagonal = HueCurveKind.LumLum.Neutral(HueCurveKind.LumLum.Frame(style));
        return new(diagonal, diagonal, diagonal, diagonal);
    }

    public Option<ColorTransform> Graded(GradingStyle style, float preserveHue)
        => from frame in Frame | Some(HueCurveKind.LumLum.Frame(style))
           where !Seq(Red, Green, Blue, Master).ForAll(curve => HueCurveKind.LumLum.IsIdentity(curve, frame))
           select (ColorTransform)new ColorTransform.RgbCurve(
               style, HueCurveKind.LumLum.Fit(Red, frame), HueCurveKind.LumLum.Fit(Green, frame), HueCurveKind.LumLum.Fit(Blue, frame), HueCurveKind.LumLum.Fit(Master, frame), preserveHue);
}

[SmartEnum<string>]
public sealed partial class HueCurveKind {
    private static readonly CurveFrame s_gain = new(Vector2.Zero, new Vector2(1f, 2f));

    public static readonly HueCurveKind HueHue = new("hue-hue", periodic: true, slope: 1f, level: 0f, static _ => new CurveFrame(new Vector2(0f, -0.5f), new Vector2(1f, 1.5f)));
    public static readonly HueCurveKind HueSat = new("hue-sat", periodic: true, slope: 0f, level: 1f, static _ => s_gain);
    public static readonly HueCurveKind HueLum = new("hue-lum", periodic: true, slope: 0f, level: 1f, static _ => s_gain);
    public static readonly HueCurveKind LumSat = new("lum-sat", periodic: false, slope: 0f, level: 1f, static style => new CurveFrame(new Vector2(style.Low, 0f), new Vector2(style.High, 2f)));
    public static readonly HueCurveKind SatSat = new("sat-sat", periodic: false, slope: 1f, level: 0f, static _ => s_gain);
    public static readonly HueCurveKind LumLum = new("lum-lum", periodic: false, slope: 1f, level: 0f, static style => new CurveFrame(new Vector2(style.Low), new Vector2(style.High)));
    public static readonly HueCurveKind SatLum = new("sat-lum", periodic: false, slope: 0f, level: 1f, static _ => s_gain);
    public static readonly HueCurveKind HueFx = new("hue-fx", periodic: true, slope: 0f, level: 0f, static _ => new CurveFrame(new Vector2(0f, -0.5f), new Vector2(1f, 0.5f)));

    private readonly bool _periodic;
    private readonly float _slope;
    private readonly float _level;

    [UseDelegateFromConstructor]
    public partial CurveFrame Frame(GradingStyle style);

    internal ToneCurve Neutral(CurveFrame frame)
        => ToneCurve.Validated((_periodic ? Fraction.Partition(7).Init : Fraction.Partition(3)).Map(at => new UnitPoint(at, Level(at, frame)))).ThrowIfFail();

    internal bool IsIdentity(ToneCurve curve, CurveFrame frame) => curve.Knots.ForAll(knot => knot.Y == Level(knot.X, frame));

    internal CurveKnots Fit(ToneCurve curve, CurveFrame frame) {
        Vector2 turn = new(1f, _slope);
        Seq<Vector2> points = toSeq(curve.Knots
            .Map(knot => frame.Low + (frame.High - frame.Low) * knot.Vector)
            .Map(point => point - turn * Turns(point.X))
            .DistinctBy(static point => point.X)
            .OrderBy(static point => point.X));
        Seq<Vector2> knots = _periodic ? points.Last.Map(last => last - turn).ToSeq() + points + points.Head.Map(first => first + turn).ToSeq() : points;
        IInterpolation spline = (Xs: knots.Map(static knot => (double)knot.X).ToArray(), Ys: knots.Map(static knot => (double)knot.Y).ToArray()) switch {
            { Xs.Length: > 2 } held => CubicSpline.InterpolatePchipSorted(held.Xs, held.Ys),
            var held => LinearSpline.InterpolateSorted(held.Xs, held.Ys),
        };
        return new([.. knots.Map(static knot => knot.X)], [.. knots.Map(static knot => knot.Y)], [.. knots.Map(knot => (float)spline.Differentiate(knot.X - Turns(knot.X)))], _periodic ? Some(_slope) : None);

        float Turns(float x) => _periodic ? float.Floor(x) : 0f;
    }

    private Fraction Level(Fraction at, CurveFrame frame)
        => Fraction.Clamped((_slope * float.Lerp(frame.Low.X, frame.High.X, (float)at) + _level - frame.Low.Y) / (frame.High.Y - frame.Low.Y));
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class GradingHueCurve {
    public HashMap<HueCurveKind, ToneCurve> Curves { get; }
    public HashMap<HueCurveKind, CurveFrame> Frames { get; }

    public static GradingHueCurve Neutral(GradingStyle style)
        => new(toHashMap(HueCurveKind.Items.Select(kind => (kind, kind.Neutral(kind.Frame(style))))), HashMap<HueCurveKind, CurveFrame>());

    public GradingHueCurve Reshaped(HueCurveKind kind, ToneCurve curve) => new(Curves.SetItem(kind, curve), Frames);

    public Option<ColorTransform> Graded(GradingStyle style, Gamut working)
        => Curves.Map((kind, curve) => (Curve: curve, Frame: Frames.Find(kind).IfNone(() => kind.Frame(style)))).Filter(static (kind, held) => !kind.IsIdentity(held.Curve, held.Frame)) switch {
            { IsEmpty: true } => None,
            var shaped => Some<ColorTransform>(new ColorTransform.HueCurve(style, working, shaped.Map(static (kind, held) => kind.Fit(held.Curve, held.Frame)))),
        };

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref HashMap<HueCurveKind, ToneCurve> curves, ref HashMap<HueCurveKind, CurveFrame> frames)
        => validationError = toSeq(HueCurveKind.Items.Except(curves.Keys)) switch { [] => null, var missing => Fault.Of(ImagingReason.Missing, missing) };
}
