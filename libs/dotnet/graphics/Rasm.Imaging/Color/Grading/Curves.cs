using System.ComponentModel.DataAnnotations;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CurveKnots(Arr<float> X, Arr<float> Y, Arr<float> Slopes, Option<float> Period);

public sealed record CurveFrame(Vector2 Low, Vector2 High);

public sealed record GradingRgbCurve(ResponseCurve Red, ResponseCurve Green, ResponseCurve Blue, ResponseCurve Master) {
    public Option<CurveFrame> Frame { get; init; }

    public static GradingRgbCurve Neutral(GradingStyle style) {
        ResponseCurve diagonal = HueCurveKind.LumLum.Neutral(HueCurveKind.LumLum.Frame(style));
        return new(diagonal, diagonal, diagonal, diagonal);
    }

    public Option<ColorTransform> Graded(GradingStyle style, float preserveHue) {
        HueCurveKind kind = HueCurveKind.LumLum;
        CurveFrame frame = Frame.IfNone(() => kind.Frame(style));
        Seq<ResponseCurve> channels = Seq(Red, Green, Blue, Master).Distinct();
        return channels.ForAll(curve => kind.IsIdentity(curve, frame)) ? None : Some(Fitted());

        ColorTransform Fitted() {
            HashMap<ResponseCurve, CurveKnots> curves = toHashMap(channels.Map(curve => (curve, kind.Fit(curve, frame))));
            return new ColorTransform.RgbCurve(style, curves[Red], curves[Green], curves[Blue], curves[Master], preserveHue);
        }
    }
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

    public bool Periodic { get; }

    private readonly float _slope;
    private readonly float _level;

    [UseDelegateFromConstructor]
    public partial CurveFrame Frame(GradingStyle style);

    internal ResponseCurve Neutral(CurveFrame frame)
        => ResponseCurve.Validated((Periodic ? Fraction.Partition(7).Init : Fraction.Partition(3)).Map(at => new UnitPoint(at, Level(at, frame)))).ThrowIfFail();

    internal bool IsIdentity(ResponseCurve curve, CurveFrame frame)
        => (_slope is 0f || curve.Blend != ResponseBlend.Step) && curve.Knots.ForAll(knot => knot.Y == Level(knot.X, frame));

    internal CurveKnots Fit(ResponseCurve curve, CurveFrame frame) {
        Vector2 turn = new(1f, _slope);
        Seq<Vector2> mapped = curve.Knots.Map(knot => frame.Low + (frame.High - frame.Low) * knot.Vector).Strict();
        Seq<Vector2> points = Periodic ? Wrapped() : mapped;
        Seq<CurveSpan> spans = new Response<double>((Periodic ? points.Map(point => point - turn) + points + points.Map(point => point + turn) : points)
            .Map(static point => new Knot<double>(point.X, point.Y))) { Blend = curve.Blend }.Spans
            .Filter(span => !Periodic || (span.From.At >= (points[^1] - turn).X && span.To.At <= (points[0] + turn).X)).Strict();
        Seq<(double X, double Y, double Slope)> ending = Periodic ? [] : Seq(((double)points[^1].X, (double)points[^1].Y, spans.Last.Map(static last => last.Arriving).IfNone(0d)));
        Seq<(double X, double Y, double Slope)> knots = (spans.Bind(static span =>
            Seq((span.From.At, span.From.Value, span.Leaving), (span.To.At, span.To.Value, span.Arriving))) + ending).Distinct().Strict();
        return new([.. knots.Map(static knot => (float)knot.X)], [.. knots.Map(static knot => (float)knot.Y)], [.. knots.Map(static knot => (float)knot.Slope)],
            Periodic ? Some(_slope) : None);

        Seq<Vector2> Wrapped()
            => toSeq(mapped.Map(point => (Whole: float.Floor(point.X), Point: point - turn * float.Floor(point.X)))
                    .GroupBy(static held => held.Point.X).OrderBy(static phase => phase.Key))
                .Bind(static phase => toSeq(phase).Filter(held => held.Whole.Equals(phase.First().Whole))).Map(static held => held.Point).Strict();
    }

    private Fraction Level(Fraction at, CurveFrame frame) => Fraction.Clamped((_slope * float.Lerp(frame.Low.X, frame.High.X, (float)at) + _level - frame.Low.Y) / (frame.High.Y - frame.Low.Y));
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class GradingHueCurve {
    public HashMap<HueCurveKind, ResponseCurve> Curves { get; }
    public HashMap<HueCurveKind, CurveFrame> Frames { get; }

    public static GradingHueCurve Neutral(GradingStyle style) => new(toHashMap(HueCurveKind.Items.Select(kind => (kind, kind.Neutral(kind.Frame(style))))), HashMap<HueCurveKind, CurveFrame>());

    public GradingHueCurve Reshaped(HueCurveKind kind, ResponseCurve curve) => new(Curves.SetItem(kind, curve), Frames);

    public Option<ColorTransform> Graded(GradingStyle style, Gamut working)
        => Curves.Map((kind, curve) => (Curve: curve, Frame: Frames.Find(kind).IfNone(() => kind.Frame(style)))).Filter(static (kind, held) => !kind.IsIdentity(held.Curve, held.Frame)) switch {
            { IsEmpty: true } => None,
            var shaped => Some<ColorTransform>(new ColorTransform.HueCurve(style, working, shaped.Map(static (kind, held) => kind.Fit(held.Curve, held.Frame)))),
        };

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref HashMap<HueCurveKind, ResponseCurve> curves, ref HashMap<HueCurveKind, CurveFrame> frames)
        => validationError = toSeq(HueCurveKind.Items.Except(curves.Keys)) switch {
            [_, ..] and var missing => Fault.Of(ImagingReason.Missing, missing),
            _ => frames.Values.FirstOrDefault(static frame => !Vector2.AllWhereAllBitsSet(Vector2.IsFinite(frame.High - frame.Low) & Vector2.GreaterThan(frame.High, frame.Low)))
                is { } invalid ? Fault.Of(ImagingReason.Degenerate, invalid) : null,
        };
}

public sealed record HueCurveGrade(GradingHueCurve Curves) : IEffect<HueCurveGrade> {
    public static HueCurveGrade Default { get; } = new(GradingHueCurve.Neutral(GradingStyle.Linear));

    public Fin<HueCurveGrade> Pinned(HueCurveKind curve, HueRange around)
        => from pins in Seq(-0.5f, 0f, 0.5f).Traverse(side => Fraction.Validated(Euclid.Modulus(around.Center.X + side * around.Width.X, 1f))).As()
           let tone = Curves.Curves[curve]
           let added = pins.Distinct().Filter(at => !tone.Knots.Exists(knot => knot.X == at)).Map(at => new UnitPoint(at, tone.At(at)))
           from knots in tone.With(toSeq((tone.Knots + added).OrderBy(static knot => knot.X)))
           select this with { Curves = Curves.Reshaped(curve, knots) };

    public Option<Func<Vector3, Fin<HueCurveGrade>>> AroundHue()
        => Some<Func<Vector3, Fin<HueCurveGrade>>>(light => HueRange.Create(Vector3.Zero, new Vector3(1f / 6f), Vector3.Zero).Around(light)
            .Bind(around => toSeq(HueCurveKind.Items).Filter(static kind => kind.Periodic).FoldM(this, (state, curve) => state.Pinned(curve, around)).As()));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, Curves.Graded(GradingStyle.Linear, context.Working));
}

public sealed record PointCurveGrade(GradingRgbCurve Curves, [property: Range(0f, 1f)] float PreserveHue = 0f) : IEffect<PointCurveGrade> {
    public static PointCurveGrade Default { get; } = new(GradingRgbCurve.Neutral(GradingStyle.Linear));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, Curves.Graded(GradingStyle.Linear, PreserveHue));
}
