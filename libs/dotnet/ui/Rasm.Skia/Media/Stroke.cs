using Rasm.Skia.Editing.Values;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Skia.Media;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Stroke(ColorValue Color) {
    private static readonly float s_miter = new SKPaint().Using(static paint => paint.StrokeMiter);

    public Seq<Seq<PathEffect>> Patterns { get; init; }
    public SKStrokeCap Cap { get; init; } = SKStrokeCap.Round;
    public SKStrokeJoin Join { get; init; } = SKStrokeJoin.Round;
    public float MiterLimit { get; init => field = value is >= 0f and < float.PositiveInfinity ? value : s_miter; } = s_miter;

    internal bool Timed => PathEffect.AnyTimed(Patterns);

    internal Seq<PathEffect> Pattern(uint ordinal)
        => Patterns.Count is var count and > 0 ? Patterns[(int)(ordinal % (uint)count)] : [];
}

public closed record PathEffect {
    internal bool Timed
        => this switch {
            Dash { Drift: var drift } => Moves(drift),
            Stamp { Drift: var drift } => Moves(drift),
            Parallel { Branches: var branches } => AnyTimed(branches),
            Trim or Corner or Discrete => false,
        };

    private static bool Moves(float drift) => drift is not 0f && float.IsFinite(drift);

    internal static bool AnyTimed(Seq<Seq<PathEffect>> branches) => branches.Exists(static branch => branch.Exists(static effect => effect.Timed));

    private static double PhaseAt(float phase, float drift, float clock, double period) => double.FusedMultiplyAdd(drift, clock, phase) % period;

    internal static Option<SKPathEffect> Compose(Seq<PathEffect> pattern, float width, float clock)
        => Optional(Combined(pattern, effect => effect switch {
            Dash dash => SKPathEffect.CreateDash([.. dash.Rhythm.Map(beat => beat * width)], (float)(PhaseAt(dash.Phase, dash.Drift, clock, dash.Period) * width)),
            Trim { From: var from, To: var to } when from > to => SKPathEffect.CreateTrim((float)to, (float)from, SKTrimPathEffectMode.Inverted),
            Trim { From: var from, To: var to } => SKPathEffect.CreateTrim((float)from, (float)to),
            Stamp stamp => SKPathEffect.Create1DPath(
                stamp.Mark.Path, (float)stamp.Advance, (float)PhaseAt(stamp.Phase, stamp.Drift, clock, (float)stamp.Advance), stamp.Style),
            Corner { Radius: var radius } => SKPathEffect.CreateCorner((float)radius),
            Discrete { Deviation: 0f } => null,
            Discrete { Segment: var segment, Deviation: var deviation, Seed: var seed } => SKPathEffect.CreateDiscrete((float)segment, deviation, seed),
            Parallel { Branches: var branches } => Combined(branches, branch => Compose(branch, width, clock).ValueUnsafe(), SKPathEffect.CreateSum),
        }, static (first, second) => SKPathEffect.CreateCompose(second, first)));

    private static SKPathEffect? Combined<T>(Seq<T> parts, Func<T, SKPathEffect?> make, Func<SKPathEffect, SKPathEffect, SKPathEffect?> combine)
        => parts.Fold((SKPathEffect?)null, (held, part) => (held, make(part)) switch {
            (SKPathEffect first, SKPathEffect second) => first.Using(one => second.Using(two => combine(one, two))),
            (var first, var second) => first ?? second,
        });

    public sealed record Dash : PathEffect {
        private Dash(Seq<float> rhythm, double period) => (Rhythm, Period) = (rhythm, period);

        public Seq<float> Rhythm { get; }
        public float Phase { get; init; }
        public float Drift { get; init; }
        internal double Period { get; }

        [MethodShape]
        public static Fin<Dash> Validated(Seq<float> rhythm) {
            Seq<float> beats = rhythm.Strict();
            double period = beats.AsEnumerable().Sum(static beat => (double)beat);
            return Fault.Unless(int.IsEvenInteger(beats.Count) && period is > 0d and <= float.MaxValue
                && beats.ForAll(static beat => beat >= 0f), SkiaReason.Range, rhythm).Map(_ => new Dash(beats, period));
        }
    }

    public sealed record Trim(Fraction From, Fraction To) : PathEffect;

    public sealed record Stamp(Shape.Outlined Mark, Factor Advance) : PathEffect {
        public SKPath1DPathEffectStyle Style { get; init; } = SKPath1DPathEffectStyle.Rotate;
        public float Phase { get; init; }
        public float Drift { get; init; }
    }

    public sealed record Corner(Factor Radius) : PathEffect;

    public sealed record Parallel(Seq<Seq<PathEffect>> Branches) : PathEffect;

    public sealed record Discrete : PathEffect {
        private Discrete(Factor segment, float deviation, uint seed) => (Segment, Deviation, Seed) = (segment, deviation, seed);

        public Factor Segment { get; }
        public float Deviation { get; }
        public uint Seed { get; }

        [MethodShape]
        public static Fin<Discrete> Validated(Factor segment, float deviation, uint seed = 0u)
            => Fault.Unless(deviation is >= 0f and < float.PositiveInfinity, SkiaReason.Range, deviation)
                .Map(_ => new Discrete(segment, deviation, seed));
    }
}
