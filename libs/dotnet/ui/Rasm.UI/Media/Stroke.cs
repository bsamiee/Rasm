using Rasm.UI.Editing.Values;
using SkiaSharp;

namespace Rasm.UI.Media;

// --- [MODELS] --------------------------------------------------------------------------

public closed record PathEffect {
    internal bool Timed
        => this switch {
            Dash { Drift: not 0f } => true,
            Dash or Trim or Stamp or Corner => false,
        };

    internal SKPathEffect? Effect(float width, float clock)
        => this switch {
            Dash dash => SKPathEffect.CreateDash([.. dash.Rhythm.Map(beat => beat * width)], dash.Drift * width * clock),
            Trim { From: var from, To: var to } when from > to => SKPathEffect.CreateTrim((float)to, (float)from, SKTrimPathEffectMode.Inverted),
            Trim { From: var from, To: var to } => SKPathEffect.CreateTrim((float)from, (float)to),
            Stamp { Mark.Path: var mark, Advance: var advance } => SKPathEffect.Create1DPath(mark, (float)advance, 0f, SKPath1DPathEffectStyle.Rotate),
            Corner { Radius: var radius } => SKPathEffect.CreateCorner((float)radius),
        };

    public sealed record Dash : PathEffect {
        private Dash(Seq<float> rhythm) => Rhythm = rhythm;

        public Seq<float> Rhythm { get; }
        public float Drift { get; init; }

        public static Fin<Dash> Validated(Seq<float> rhythm)
            => Fault.Unless(rhythm.Count >= 2 && int.IsEvenInteger(rhythm.Count) && rhythm.ForAll(static beat => float.IsFinite(beat) && beat >= 0f) && rhythm.Exists(static beat => beat > 0f),
                UIReason.Range, rhythm).Map(_ => new Dash(rhythm));
    }

    public sealed record Trim(Fraction From, Fraction To) : PathEffect;

    public sealed record Stamp(Shape.Outlined Mark, Factor Advance) : PathEffect;

    public sealed record Corner(Factor Radius) : PathEffect;
}

public sealed record Stroke(ColorValue Color) {
    public Seq<Seq<PathEffect>> Patterns { get; init; }
    public SKStrokeCap Cap { get; init; } = SKStrokeCap.Round;
    public SKStrokeJoin Join { get; init; } = SKStrokeJoin.Round;

    internal bool Timed => Patterns.Exists(static cycle => cycle.Exists(static pattern => pattern.Timed));
}
