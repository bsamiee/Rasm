using System.Runtime.Intrinsics;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Styling;
using Wacton.Unicolour;

namespace Rasm.Skia.Media;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ColorValue {

    // --- [FACTS]

    public Fraction Alpha { get; init; } = Fraction.MaxValue;
    public Option<ColorValue> Fallback { get; init; }

    public Option<Unicolour> Literal
        => Resolved(static value => value.Literal, static _ => None);

    internal Option<Unicolour> Resolved(Func<ColorValue, Option<Unicolour>> read, Func<ColorValue, Option<Unicolour>> context,
        Func<Unicolour, Unicolour>? grounded = null, Option<Unicolour> missing = default)
        => (this switch {
            Fixed { Color: var color } => Some(color),
            Mixed mixed => from start in read(mixed.From)
                           from end in read(mixed.To)
                           select start.Mix(end, mixed.Space, (float)mixed.Amount, mixed.Turn),
            Contrasting contrasting => read(contrasting.Over).Bind(over => {
                Unicolour background = grounded is null ? over : grounded(over);
                return Optional(contrasting.Candidates.Choose(read).MaxBy(candidate => Faded(candidate).ContrastOver(background)));
            }),
            Relative relative => read(relative.From).Map(relative.Shifted),
            Ground or Ink or Fill or Hue or Current or Data => context(this),
        } || Fallback.Bind(read) || missing)
            .Map(Faded);

    private Unicolour Faded(Unicolour color) => Alpha == Fraction.MaxValue ? color : color.WithAlpha(color.Alpha.A * (float)Alpha);

    // --- [CASES]

    public sealed record Fixed(Unicolour Color) : ColorValue;

    public sealed record Ground : ColorValue;

    public sealed record Ink(Styling.Ink Level) : ColorValue;

    public sealed record Fill(Option<StyleState> Tone = default) : ColorValue;

    public sealed record Hue(PaletteHue Of) : ColorValue;

    public sealed record Current(Channel Channel) : ColorValue {
        public Option<StyleState> State { get; init; }
    }

    public sealed record Data : ColorValue;

    public sealed record Mixed(ColorValue From, ColorValue To, Fraction Amount) : ColorValue {
        public ColourSpace Space { get; init; } = ColourSpace.Oklab;
        public HueSpan Turn { get; init; } = HueSpan.Shorter;
    }

    public sealed record Contrasting(ColorValue Over, Seq<ColorValue> Candidates) : ColorValue;

    public sealed record Relative(ColorValue From, ColourSpace Space) : ColorValue {
        public Vector256<double> Scale { get; init; } = Vector256<double>.One;
        public Vector256<double> Offset { get; init; }

        internal Unicolour Shifted(Unicolour origin) {
            (double first, double second, double third) = origin.GetRepresentation(Space);
            Vector256<double> channels = Vector256.Create(first, second, third, origin.Alpha.A);
            Vector256<double> shifted = Vector256.FusedMultiplyAdd(Vector256.ConditionalSelect(Vector256.IsNaN(channels), Vector256<double>.Zero, channels), Scale, Offset);
            return new(origin.Configuration, Space, shifted[0], shifted[1], shifted[2], double.IsNaN(shifted[3]) ? 0d : double.Clamp(shifted[3], 0d, 1d));
        }
    }
}

public sealed record DataSeries(uint Ordinal) {
    public Option<ColorValue> Color { get; init; }
    public Option<double> Value { get; init; }
}

public sealed record Stop(ColorValue Color, Fraction At);
