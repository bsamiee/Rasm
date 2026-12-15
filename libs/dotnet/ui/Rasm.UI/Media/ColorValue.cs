using System.Numerics;
using Rasm.UI.Editing.Values;
using Rasm.UI.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Media;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ColorValue {

    // --- [FACTS]

    public Fraction Alpha { get; init; } = Fraction.MaxValue;
    public Option<ColorValue> Fallback { get; init; }

    internal Option<Unicolour> Literal
        => (this switch {
            Fixed { Color: var color } => Some(color),
            Mixed mixed => from from in mixed.From.Literal
                           from to in mixed.To.Literal
                           select from.Mix(to, mixed.Space, (float)mixed.Amount, mixed.Hue, premultiplyAlpha: true),
            Contrasting contrasting => from over in contrasting.Over.Literal
                                       from candidates in contrasting.Candidates.Traverse(static candidate => candidate.Literal).As()
                                       from strongest in toSeq(candidates.OrderByDescending(candidate => candidate.Contrast(over))).Head
                                       select strongest,
            Relative relative => relative.From.Literal.Map(origin => relative.Shifted(origin.ToSKColorF())),
            Ground or Ink or Fill or Hue or Current or Data => None,
        }).Map(Faded);

    private Unicolour Faded(Unicolour color) => new(color.Configuration, ColourSpace.Rgb, color.Rgb.Tuple, color.Alpha.A * (float)Alpha);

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
        public HueSpan Hue { get; init; } = HueSpan.Shorter;
    }

    public sealed record Contrasting(ColorValue Over, Seq<ColorValue> Candidates) : ColorValue;

    public sealed record Relative(ColorValue From, ColourSpace Space) : ColorValue {
        public Vector4 Scale { get; init; } = Vector4.One;
        public Vector4 Offset { get; init; } = Vector4.Zero;

        internal Unicolour Shifted(SKColorF origin) => Built(Vector4.FusedMultiplyAdd(Channels(origin.ToUnicolour().GetRepresentation(Space), origin.Alpha), Scale, Offset));

        private Unicolour Built(Vector4 shifted) => new(Space, shifted.X, shifted.Y, shifted.Z, float.Clamp(shifted.W, 0f, 1f));

        private static Vector4 Channels(ColourRepresentation channels, float alpha) => new(Defined(channels.First), Defined(channels.Second), Defined(channels.Third), alpha);

        private static float Defined(double channel)
            => channel switch {
                double.NaN => 0f,
                _ => (float)channel,
            };
    }
}

public sealed record DataSeries(uint Ordinal) {
    public Option<ColorValue> Color { get; init; }
    public Option<double> Value { get; init; }
}

public sealed record Stop(ColorValue Color, Fraction At);
