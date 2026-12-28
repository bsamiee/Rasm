using System.ComponentModel;
using Rasm.Drafting.Linework;
using Rasm.Editing.Values;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Media;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class StrokeAlignment {
    public static readonly StrokeAlignment Inside = new(-1f);
    public static readonly StrokeAlignment Center = new(0f);
    public static readonly StrokeAlignment Outside = new(1f);

    internal float Side { get; }
}

public sealed record Stroke(Paint Paint) {
    private static readonly float s_miter = new SKPaint().Using(static paint => paint.StrokeMiter);

    [Description("Width of this stroke. The stroke length of the style without one")]
    public Option<StyleLength> Width { get; init; }
    [Description("Side of the edge of a view the stroke lies on. A line in a plot lies on its path")]
    public StrokeAlignment Alignment { get; init; } = StrokeAlignment.Inside;
    [Description("Distance the stroke keeps from the edge, on the side it lies on")]
    public StyleLength Offset { get; init; } = new();
    [Description("Effects along the line, first to last. A series takes the row of its ordinal")]
    public Seq<Seq<PathEffect>> Patterns { get; init; }
    public SKStrokeCap Cap { get; init; } = SKStrokeCap.Round;
    public SKStrokeJoin Join { get; init; } = SKStrokeJoin.Round;
    public float MiterLimit { get; init => field = value is >= 0f and < float.PositiveInfinity ? value : s_miter; } = s_miter;

    [Description("A line of a drafting practice at its width on paper, with 72 points to an inch")]
    public static Stroke Of(StrokeStyle style, ColorValue ink) {
        Fraction screening = Fraction.Clamped((float)style.Screening.DecimalFractions.ToDouble());
        ColorValue screened = screening == Fraction.MaxValue ? ink : new ColorValue.Mixed(new ColorValue.Ground(), ink, screening);
        return new(screened with { Alpha = Fraction.Clamped((float)screened.Alpha * (1f - (float)style.Transparency.DecimalFractions.ToDouble())) }) {
            Width = new StyleLength((float)style.Width.Width.DtpPoints.ToDouble()),
            Patterns = style.IsContinuous ? [] : [Seq<PathEffect>(PathEffect.Dash.Of(style))],
            Cap = style.Cap.Map(butt: SKStrokeCap.Butt, round: SKStrokeCap.Round),
            Join = SKStrokeJoin.Miter,
        };
    }

    internal PaintInputs Inputs => Paint.Inputs with { Timed = Paint.Inputs.Timed || PathEffect.AnyTimed(Patterns) };

    internal StrokeLine Line(float width, uint ordinal, float clock)
        => Line(width, Patterns.Count is var count and > 0 ? Patterns[(int)(ordinal % (uint)count)] : [], clock);

    internal float Reach(float width) => Patterns.Add([]).Map(pattern => Line(width, pattern, clock: 0f).Reach).Max(0f);

    private StrokeLine Line(float width, Seq<PathEffect> pattern, float clock)
        => new(width, Cap, Join, MiterLimit, pattern, pattern.Exists(static effect => effect.Timed) ? clock : 0f);
}

internal sealed record StrokeLine(float Width, SKStrokeCap Cap, SKStrokeJoin Join, float Miter, Seq<PathEffect> Pattern, float Clock) {
    internal bool Filled { get; init; }

    internal bool Fits => Pattern.Exists(static effect => effect.Fitted);

    internal float Reach {
        get {
            using SKPaint paint = Styled(new SKPaint(), PathEffect.Compose(Pattern, Width, Clock));
            return paint.GetFastBounds(SKRect.Empty, out SKRect reach)
                ? float.Max(float.Max(-reach.Left, reach.Right), float.Max(-reach.Top, reach.Bottom)) : Width / 2f;
        }
    }

    internal SKPaint Styled(SKPaint paint) => Styled(paint, Fits ? None : PathEffect.Compose(Pattern, Width, Clock));

    private SKPaint Styled(SKPaint paint, Option<SKPathEffect> effect) {
        paint.Style = Filled ? SKPaintStyle.StrokeAndFill
            : Fits && Pattern.Exists(static held => held is PathEffect.Stamp) ? SKPaintStyle.Fill : SKPaintStyle.Stroke;
        (paint.StrokeWidth, paint.StrokeCap, paint.StrokeJoin, paint.StrokeMiter) = (Width, Cap, Join, Miter);
        effect.Iter(held => {
            using SKPathEffect owned = held;
            paint.PathEffect = owned;
        });
        return paint;
    }

    internal SKPath Fitted(SKPath path) {
        Seq<PathEffect> before = Pattern.TakeWhile(static effect => !effect.Fitted).Strict();
        Seq<PathEffect> fitted = Pattern.Skip(before.Count).Strict();
        return Outline.Built(whole => {
            using SKPath spine = Applied(path, PathEffect.Compose(before, Width, Clock));
            using SKPathMeasure measure = new(spine);
            do {
                using SKPath contour = Outline.Built(part => {
                    if (measure.GetSegment(0f, measure.Length, part, startWithMoveTo: true) && measure.IsClosed) part.Close();
                });
                using SKPath marks = Applied(contour, PathEffect.Compose(fitted, Width, Clock, Some((measure.Length, measure.IsClosed))));
                whole.AddPath(marks);
            } while (measure.NextContour());
        });

        static SKPath Applied(SKPath source, Option<SKPathEffect> effect)
            => Outline.Built(applied => {
                using SKPathEffect? held = effect.ValueUnsafe();
                using SKPaint line = new() { Style = SKPaintStyle.Stroke, PathEffect = held };
                _ = line.GetFillPath(source, applied);
            });
    }
}

public closed record PathEffect {
    public sealed record Dash : PathEffect {
        [Description("Marks and gaps in turn, in widths of the stroke")]
        public Seq<float> Rhythm { get; }
        public float Phase { get; init; }
        public float Drift { get; init; }
        [Description("Stretches the marks and gaps of each line so that it opens and closes on a whole mark, and a closed one holds whole periods")]
        public bool Fits { get; init; }
        internal double Period { get; }

        private Dash(Seq<float> rhythm, double period) => (Rhythm, Period) = (rhythm, period);

        [MethodShape]
        public static Fin<Dash> Validated(Seq<float> rhythm) {
            Seq<float> beats = rhythm.Strict();
            double period = beats.AsEnumerable().Sum(static beat => (double)beat);
            return Fault.Unless(int.IsEvenInteger(beats.Count) && period is > 0d and <= float.MaxValue
                && beats.ForAll(static beat => beat >= 0f), SkiaReason.Range, rhythm).Map(_ => new Dash(beats, period));
        }

        internal static Dash Of(StrokeStyle style)
            => Validated(toSeq(style.Pattern).Map(beat => float.Abs((float)(beat / style.Width.Width).ToDouble()))).ThrowIfFail() with { Fits = true };
    }

    public sealed record Trim(Fraction From, Fraction To) : PathEffect;

    public sealed record Stamp(Shape.Outlined Mark, Factor Advance) : PathEffect {
        public SKPath1DPathEffectStyle Style { get; init; } = SKPath1DPathEffectStyle.Rotate;
        public float Phase { get; init; }
        public float Drift { get; init; }
        [Description("Stretches the advance along each line so that a mark stands at both ends, and a closed one repeats without a seam")]
        public bool Fits { get; init; }
    }

    public sealed record Corner(Factor Radius) : PathEffect;

    public sealed record Parallel(Seq<Seq<PathEffect>> Branches) : PathEffect;

    public sealed record Discrete : PathEffect {
        public Factor Segment { get; }
        public float Deviation { get; }
        public uint Seed { get; }

        private Discrete(Factor segment, float deviation, uint seed) => (Segment, Deviation, Seed) = (segment, deviation, seed);

        [MethodShape]
        public static Fin<Discrete> Validated(Factor segment, float deviation, uint seed = 0u)
            => Fault.Unless(deviation is >= 0f and < float.PositiveInfinity, SkiaReason.Range, deviation)
                .Map(_ => new Discrete(segment, deviation, seed));
    }

    private const double Shy = 1d - 1e-5d;

    internal bool Timed
        => this switch {
            Dash { Drift: var drift } => Moves(drift),
            Stamp { Drift: var drift } => Moves(drift),
            Parallel { Branches: var branches } => AnyTimed(branches),
            Trim or Corner or Discrete => false,
        };

    internal bool Fitted
        => this switch {
            Dash { Fits: var fits } => fits,
            Stamp { Fits: var fits } => fits,
            Parallel { Branches: var branches } => branches.Exists(static branch => branch.Exists(static effect => effect.Fitted)),
            Trim or Corner or Discrete => false,
        };

    private static bool Moves(float drift) => drift is not 0f && float.IsFinite(drift);

    internal static bool AnyTimed(Seq<Seq<PathEffect>> branches) => branches.Exists(static branch => branch.Exists(static effect => effect.Timed));

    private static double PhaseAt(float phase, float drift, float clock, double period) => double.FusedMultiplyAdd(drift, clock, phase) % period;

    internal static Option<SKPathEffect> Compose(Seq<PathEffect> pattern, float width, float clock, Option<(float Length, bool Closed)> contour = default) {
        return Optional(Combined(pattern, effect => effect switch {
            Dash dash => Dashed(dash, width * Stretch(dash.Fits, dash.Period * width, (double)dash.Rhythm[0] * width)),
            Trim { From: var from, To: var to } when from > to => SKPathEffect.CreateTrim((float)to, (float)from, SKTrimPathEffectMode.Inverted),
            Trim { From: var from, To: var to } => SKPathEffect.CreateTrim((float)from, (float)to),
            Stamp stamp => Stamped(stamp, (float)stamp.Advance * Stretch(stamp.Fits, (float)stamp.Advance, 0d)),
            Corner { Radius: var radius } => SKPathEffect.CreateCorner((float)radius),
            Discrete { Deviation: 0f } => null,
            Discrete { Segment: var segment, Deviation: var deviation, Seed: var seed } => SKPathEffect.CreateDiscrete((float)segment, deviation, seed),
            Parallel { Branches: var branches } => Combined(branches, branch => Compose(branch, width, clock, contour).ValueUnsafe(), SKPathEffect.CreateSum),
        }, static (first, second) => SKPathEffect.CreateCompose(second, first)));

        double Stretch(bool fits, double period, double mark)
            => contour.Filter(held => fits && held.Length > 0f && period > 0d)
                .Map(held => held.Closed ? LineType.Fit(held.Length / period) : LineType.Fit(held.Length / period, mark / period) * Shy).IfNone(1d);

        SKPathEffect? Dashed(Dash dash, double unit)
            => SKPathEffect.CreateDash([.. dash.Rhythm.Map(beat => (float)(beat * unit))], (float)(PhaseAt(dash.Phase, dash.Drift, clock, dash.Period) * unit));

        SKPathEffect? Stamped(Stamp stamp, double advance)
            => SKPathEffect.Create1DPath(stamp.Mark.Path, (float)advance, (float)PhaseAt(stamp.Phase, stamp.Drift, clock, advance), stamp.Style);
    }

    private static SKPathEffect? Combined<T>(Seq<T> parts, Func<T, SKPathEffect?> make, Func<SKPathEffect, SKPathEffect, SKPathEffect?> combine)
        => parts.Fold((SKPathEffect?)null, (held, part) => (held, make(part)) switch {
            (SKPathEffect first, SKPathEffect second) => first.Using(one => second.Using(two => combine(one, two))),
            (var first, var second) => first ?? second,
        });
}
