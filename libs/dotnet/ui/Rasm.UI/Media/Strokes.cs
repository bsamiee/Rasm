using SkiaSharp;

namespace Rasm.UI.Media;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PathEffect {
    internal virtual bool Timed => false;

    internal abstract Option<SKPathEffect> Effect(float width, float clock);

    public sealed record Dash : PathEffect {
        private Dash(Seq<float> rhythm) => Rhythm = rhythm;

        public Seq<float> Rhythm { get; }
        public float Drift { get; init; }

        internal override bool Timed => Drift is not 0f;

        public static Fin<Dash> Validated(Seq<float> rhythm)
            => Fault.Unless(rhythm.Count >= 2 && int.IsEvenInteger(rhythm.Count) && rhythm.ForAll(static beat => float.IsFinite(beat) && beat >= 0f) && rhythm.Exists(static beat => beat > 0f), UIReason.Range, rhythm)
                .Map(_ => new Dash(rhythm));

        internal override Option<SKPathEffect> Effect(float width, float clock) => Optional(SKPathEffect.CreateDash([.. Rhythm.Map(beat => beat * width)], Drift * width * clock));
    }

    public sealed record Trim(Fraction From, Fraction To) : PathEffect {
        internal override Option<SKPathEffect> Effect(float width, float clock) => Optional(SKPathEffect.CreateTrim((float)From, (float)To));
    }

    public sealed record Stamp(Shape.Outlined Mark, Factor Advance) : PathEffect {
        internal override Option<SKPathEffect> Effect(float width, float clock) => Optional(SKPathEffect.Create1DPath(Mark.Path, (float)Advance, 0f, SKPath1DPathEffectStyle.Rotate));
    }

    public sealed record Corner(Factor Radius) : PathEffect {
        internal override Option<SKPathEffect> Effect(float width, float clock) => Optional(SKPathEffect.CreateCorner((float)Radius));
    }
}

public sealed record Stroke(ColorValue Color) {
    public Seq<Seq<PathEffect>> Patterns { get; init; }
    public SKStrokeCap Cap { get; init; } = SKStrokeCap.Round;
    public SKStrokeJoin Join { get; init; } = SKStrokeJoin.Round;

    internal bool Timed => Patterns.Exists(static cycle => cycle.Exists(static pattern => pattern.Timed));
}
