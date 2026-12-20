using Rasm.Skia.Editing.Values;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Skia.Media;

public sealed record Stroke(ColorValue Color) {
    public Seq<Seq<PathEffect>> Patterns { get; init; }
    public SKStrokeCap Cap { get; init; } = SKStrokeCap.Round;
    public SKStrokeJoin Join { get; init; } = SKStrokeJoin.Round;

    internal bool Timed => Patterns.Exists(static cycle => cycle.Exists(static pattern => pattern.Timed));

    internal Seq<PathEffect> Pattern(uint ordinal)
        => Patterns.Count is var count and > 0 ? Patterns[(int)(ordinal % (uint)count)] : [];
}

public closed record PathEffect {
    internal bool Timed
        => this switch {
            Dash { Drift: not 0f } or Stamp { Drift: not 0f } => true,
            Dash or Trim or Stamp or Corner => false,
        };

    internal SKPathEffect? Effect(float width, float clock)
        => this switch {
            Dash dash => SKPathEffect.CreateDash([.. dash.Rhythm.Map(beat => beat * width)], (dash.Phase + dash.Drift * clock) * width),
            Trim { From: var from, To: var to } when from > to => SKPathEffect.CreateTrim((float)to, (float)from, SKTrimPathEffectMode.Inverted),
            Trim { From: var from, To: var to } => SKPathEffect.CreateTrim((float)from, (float)to),
            Stamp stamp => SKPathEffect.Create1DPath(stamp.Mark.Path, (float)stamp.Advance, stamp.Phase + stamp.Drift * clock, stamp.Style),
            Corner { Radius: var radius } => SKPathEffect.CreateCorner((float)radius),
        };

    internal static Option<SKPathEffect> Compose(Seq<PathEffect> pattern, float width, float clock)
        => pattern.Choose(held => Optional(held.Effect(width, clock))).Fold(Option<SKPathEffect>.None, static (inner, outer) =>
            Some(inner.Map(held => held.Using(under => outer.Using(over => SKPathEffect.CreateCompose(over, under)))).IfNone(outer)));

    public sealed record Dash : PathEffect {
        private Dash(Seq<float> rhythm) => Rhythm = rhythm;

        public Seq<float> Rhythm { get; }
        public float Phase { get; init; }
        public float Drift { get; init; }

        [MethodShape]
        public static Fin<Dash> Validated(Seq<float> rhythm)
            => Fault.Unless(int.IsEvenInteger(rhythm.Count) && rhythm.ForAll(static beat => float.IsFinite(beat) && beat >= 0f)
                && rhythm.Exists(static beat => beat > 0f),
                SkiaReason.Range, rhythm).Map(_ => new Dash(rhythm));
    }

    public sealed record Trim(Fraction From, Fraction To) : PathEffect;

    public sealed record Stamp(Shape.Outlined Mark, Factor Advance) : PathEffect {
        public SKPath1DPathEffectStyle Style { get; init; } = SKPath1DPathEffectStyle.Rotate;
        public float Phase { get; init; }
        public float Drift { get; init; }
    }

    public sealed record Corner(Factor Radius) : PathEffect;
}
