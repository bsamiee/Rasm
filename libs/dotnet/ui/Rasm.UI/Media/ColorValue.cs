using System.Runtime.Intrinsics;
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

    public Option<Unicolour> Literal
        => (this switch {
            Fixed { Color: var color } => Some(color),
            Mixed mixed => from start in mixed.From.Literal
                           from end in mixed.To.Literal
                           select start.Mix(end, mixed.Space, (float)mixed.Amount, mixed.Turn),
            Contrasting contrasting => from over in contrasting.Over.Literal
                                       from candidates in contrasting.Candidates.Traverse(static candidate => candidate.Literal).As()
                                       from strongest in Optional(candidates.MaxBy(candidate => candidate.ContrastOver(over)))
                                       select strongest,
            Relative relative => relative.From.Literal.Map(relative.Shifted),
            Ground or Ink or Fill or Hue or Current or Data => None,
        } || Fallback.Bind(static fallback => fallback.Literal))
            .Map(color => color.WithAlpha(color.Alpha.A * (float)Alpha));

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
            return new(origin.Configuration, Space, shifted[0], shifted[1], shifted[2], double.Clamp(shifted[3], 0d, 1d));
        }
    }
}

public sealed record DataSeries(uint Ordinal) {
    public Option<ColorValue> Color { get; init; }
    public Option<double> Value { get; init; }
}

public sealed record Stop(ColorValue Color, Fraction At);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SkiaColors {
    internal static SKColorSpace Srgb { get; } = SKColorSpace.CreateSrgb();

    private static readonly SKRuntimeColorFilterBuilder s_tint = SKRuntimeEffect.BuildColorFilter("""
        layout(color) uniform half4 tint;
        half4 main(half4 drawn) {
            return half4(tint.rgb, 1.0) * (tint.a * drawn.a);
        }
        """);

    extension(SKColorF color) {
        internal Unicolour ToUnicolour() => new(ColourSpace.Rgb, color.Red, color.Green, color.Blue, color.Alpha);

        internal double Contrast(SKColorF ground) => color.ToUnicolour().ContrastOver(ground.ToUnicolour());

        internal SKColorFilter Tinting() {
            using SKRuntimeEffectUniforms uniforms = new(s_tint.Effect) { ["tint"] = color };
            return s_tint.Effect.ToColorFilter(uniforms);
        }
    }
}

internal static class Unicolours {
    extension(Unicolour colour) {
        internal SKColorF ToSKColorF() {
            Rgb standard = (colour.Configuration == Configuration.Default ? colour : colour.ConvertToConfiguration(Configuration.Default)).Rgb;
            return new((float)standard.R, (float)standard.G, (float)standard.B, (float)colour.Alpha.A);
        }

        internal SKColorF Mapped(Configuration gamut) => colour.ConvertToConfiguration(gamut).MapToRgbGamut().ToSKColorF();

        internal Unicolour WithAlpha(double alpha) => new(colour.Configuration, ColourSpace.Rgb, colour.Rgb.Tuple, alpha);

        internal double ContrastOver(Unicolour ground) {
            Unicolour opaque = ground.WithAlpha(1d);
            return colour.Blend(opaque, BlendMode.Normal).Contrast(opaque);
        }
    }
}
