using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What the unit square a curve is drawn in stands for, in the numbers of a style")]
public sealed record CurveFrame(Vector2 Low, Vector2 High);

[SmartEnum<string>]
public sealed partial class HueCurveKind {
    private static readonly CurveFrame s_gain = new(Vector2.Zero, new Vector2(1f, 2f));

    public static readonly HueCurveKind HueHue = new("hue-hue", periodic: true, slope: 1f, level: 0f, static _ => new CurveFrame(new Vector2(0f, -0.5f), new Vector2(1f, 1.5f)));
    public static readonly HueCurveKind HueSat = new("hue-sat", periodic: true, slope: 0f, level: 1f, static _ => s_gain);
    public static readonly HueCurveKind HueLum = new("hue-lum", periodic: true, slope: 0f, level: 1f, static _ => s_gain);
    public static readonly HueCurveKind LumSat = new("lum-sat", periodic: false, slope: 0f, level: 1f, static style => new CurveFrame(new Vector2(style.Levels.Low, 0f), new Vector2(style.Levels.High, 2f)));
    public static readonly HueCurveKind SatSat = new("sat-sat", periodic: false, slope: 1f, level: 0f, static _ => s_gain);
    public static readonly HueCurveKind LumLum = new("lum-lum", periodic: false, slope: 1f, level: 0f, static style => new CurveFrame(new Vector2(style.Levels.Low), new Vector2(style.Levels.High)));
    public static readonly HueCurveKind SatLum = new("sat-lum", periodic: false, slope: 0f, level: 1f, static _ => s_gain);
    public static readonly HueCurveKind HueFx = new("hue-fx", periodic: true, slope: 0f, level: 0f, static _ => new CurveFrame(new Vector2(0f, -0.5f), new Vector2(1f, 0.5f)));

    private readonly bool _periodic;
    private readonly float _slope;
    private readonly float _level;

    [Description("How far the curve climbs over one turn of hue. None for a curve that does not close")]
    public Option<float> Period => _periodic ? Some(_slope) : None;

    [UseDelegateFromConstructor]
    public partial CurveFrame Frame(GradingStyle style);

    internal ResponseCurve Neutral
        => ResponseCurve.Validated((_periodic ? Fraction.Partition(7).Init : Fraction.Partition(3)).Map(at => new UnitPoint(at, Level(at, Frame(GradingStyle.Linear))))).ThrowIfFail();

    internal bool IsIdentity(ResponseCurve curve, CurveFrame frame)
        => (_slope is 0f || curve.Blend != ResponseBlend.Step) && curve.Knots.ForAll(knot => knot.Y == Level(knot.X, frame));

    internal Arr<Vector3> Fit(ResponseCurve curve, CurveFrame frame) {
        Vector2 turn = new(1f, _slope);
        Seq<Vector2> mapped = curve.Knots.Map(knot => frame.Low + (frame.High - frame.Low) * knot.Vector).Strict();
        Seq<Vector2> points = _periodic ? Wrapped() : mapped;
        Seq<CurveSpan> spans = new Response<double>((_periodic ? points.Map(point => point - turn) + points + points.Map(point => point + turn) : points)
            .Map(static point => new Knot<double>(point.X, point.Y))) { Blend = curve.Blend }.Spans
            .Filter(span => !_periodic || (span.From.At >= (points[^1] - turn).X && span.To.At <= (points[0] + turn).X)).Strict();
        Seq<Vector3> ending = _periodic ? [] : [new Vector3(points[^1], (float)spans.Last.Map(static last => last.Arriving).IfNone(0d))];
        return [.. (spans.Bind(static span => Seq(Knotted(span.From, span.Leaving), Knotted(span.To, span.Arriving))) + ending).Distinct()];

        static Vector3 Knotted(Knot<double> knot, double slope) => new((float)knot.At, (float)knot.Value, (float)slope);

        Seq<Vector2> Wrapped()
            => toSeq(mapped.Map(point => (Whole: float.Floor(point.X), Point: point - turn * float.Floor(point.X)))
                    .GroupBy(static held => held.Point.X).OrderBy(static phase => phase.Key))
                .Bind(static phase => toSeq(phase).Filter(held => held.Whole.Equals(phase.First().Whole))).Map(static held => held.Point).Strict();
    }

    private Fraction Level(Fraction at, CurveFrame frame) => Fraction.Clamped((_slope * float.Lerp(frame.Low.X, frame.High.X, (float)at) + _level - frame.Low.Y) / (frame.High.Y - frame.Low.Y));
}

[Description("Curves over each channel, over all three, and over hue, saturation and light, each drawn in a unit square")]
public sealed record ColorCurves(ResponseCurve Red, ResponseCurve Green, ResponseCurve Blue, ResponseCurve Master) : IEffect<ColorCurves> {
    public static ColorCurves Default { get; } = new(HueCurveKind.LumLum.Neutral, HueCurveKind.LumLum.Neutral, HueCurveKind.LumLum.Neutral, HueCurveKind.LumLum.Neutral);

    [Description("Share of the hue the curves of the channels keep")][Range(0f, 1f)] public float PreserveHue { get; init; }
    public HashMap<HueCurveKind, ResponseCurve> Hue { get; init; } = toHashMap(HueCurveKind.Items.Select(static kind => (kind, kind.Neutral)));
    [Description("Light the curves of the channels run over. All a style holds when unset")]
    public Option<CurveFrame> Frame { get; init; }
    public HashMap<HueCurveKind, CurveFrame> Frames { get; init; }

    public Fin<Option<ColorTransform>> Graded(GradingStyle style, Gamut working) {
        return Fault.Unless((Frame.ToSeq() + toSeq(Frames.Values)).ForAll(static frame =>
                Vector2.AllWhereAllBitsSet(Vector2.IsFinite(frame.High - frame.Low) & Vector2.GreaterThan(frame.High, frame.Low))), ImagingReason.Degenerate, (Frame, Frames))
            .Map(_ => Fitted());

        Option<ColorTransform> Fitted() {
            HueCurveKind channel = HueCurveKind.LumLum;
            CurveFrame light = Frame.IfNone(() => channel.Frame(style));
            HashMap<HueCurveKind, Arr<Vector3>> hues = Hue.Map((kind, curve) => (Curve: curve, Frame: Frames.Find(kind).IfNone(() => kind.Frame(style))))
                .Filter(static (kind, held) => !kind.IsIdentity(held.Curve, held.Frame)).Map(static (kind, held) => kind.Fit(held.Curve, held.Frame));
            Seq<ColorTransform> steps = [
                .. Seq(Red, Green, Blue, Master).ForAll(curve => channel.IsIdentity(curve, light)) ? [] : Seq<ColorTransform>(new ColorTransform.RgbCurve(
                    style, channel.Fit(Red, light), channel.Fit(Green, light), channel.Fit(Blue, light), channel.Fit(Master, light), PreserveHue)),
                .. hues.IsEmpty ? [] : Seq<ColorTransform>(new ColorTransform.HueCurve(style, working, hues)),
            ];
            return steps.IsEmpty ? None : Some(ColorTransform.Of(steps));
        }
    }

    [Description("One curve with knots at both ends and in the middle of a range of hue, so a drag there leaves every other hue alone")]
    public Fin<ColorCurves> Pinned(HueCurveKind curve, HueRange around)
        => from pins in Seq(-0.5f, 0f, 0.5f).Traverse(side => Fraction.Validated(Euclid.Modulus(around.Center.X + side * around.Width.X, 1f))).As()
           let tone = Hue.Find(curve).IfNone(() => curve.Neutral)
           let added = pins.Distinct().Filter(at => !tone.Knots.Exists(knot => knot.X == at)).Map(at => new UnitPoint(at, tone.At(at)))
           from knots in tone.With(toSeq((tone.Knots + added).OrderBy(static knot => knot.X)))
           select this with { Hue = Hue.AddOrUpdate(curve, knots) };

    public Option<Func<Vector3, Fin<ColorCurves>>> AroundHue()
        => Some<Func<Vector3, Fin<ColorCurves>>>(light => HueRange.Create(Vector3.Zero, new Vector3(1f / 6f), Vector3.Zero).Around(light)
            .Bind(around => toSeq(HueCurveKind.Items).Filter(static kind => kind.Period.IsSome).FoldM(this, (state, curve) => state.Pinned(curve, around)).As()));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Graded(GradingStyle.Linear, context.Working).Map(grade => EffectResult.Graded(input, grade));
}
