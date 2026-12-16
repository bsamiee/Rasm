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
            Relative relative => relative.From.Literal.Map(origin => relative.Shifted(origin.ToSKColorF())),
            Ground or Ink or Fill or Hue or Current or Data => None,
        } || Fallback.Bind(static fallback => fallback.Literal))
            .Map(color => color.WithAlpha(color.Alpha.A * (float)Alpha));

    // --- [CASES]

    public sealed record Fixed(Unicolour Color) : ColorValue;

    public sealed record Ground : ColorValue;

    public sealed record Ink(Styling.Ink Level) : ColorValue;

    public sealed record Fill(Option<StyleState> Tone = default) : ColorValue;

    public sealed record Hue(PaletteHue Of) : ColorValue {
        internal Unicolour Resolved(PaneColors colors, Palette palette, Styling.Hue tint)
            => Of.Switch(
                accent: () => tint.Degrees.Equals(palette.Accent.Oklch.H) ? colors.Accent : colors.Hued(tint),
                mark: () => colors.Mark,
                changed: () => colors.Hued(palette.Changed.IfNone(tint)),
                good: () => colors.Hued(palette.Good),
                warning: () => colors.Hued(palette.Warning),
                failed: () => colors.Hued(palette.Failed));
    }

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
        public Vector4 Scale { get; init; } = Vector4.One;
        public Vector4 Offset { get; init; } = Vector4.Zero;

        internal Unicolour Shifted(SKColorF origin) {
            Vector4 shifted = Vector4.FusedMultiplyAdd(Vector4.Create([
                .. origin.ToUnicolour().GetRepresentation(Space).ToArray().Select(static channel => channel switch {
                    double.NaN => 0f,
                    _ => (float)channel,
                }),
                origin.Alpha,
            ]), Scale, Offset);
            return new(Space, shifted.X, shifted.Y, shifted.Z, float.Clamp(shifted.W, 0f, 1f));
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
