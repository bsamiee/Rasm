using Rasm.Skia.Media;

namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Halo(ColorValue Color, float Width, float Blur);

public sealed record TextPaint : Monoid<TextPaint> {
    public static TextPaint Empty { get; } = new();

    public Option<ColorValue> Background { get; init; }
    public Option<Halo> Halo { get; init; }
    public Option<float> Outline { get; init; }
    public HashMap<ushort, ColorValue> Palette { get; init; }

    public TextPaint Combine(TextPaint rhs)
        => new() {
            Background = rhs.Background | Background,
            Halo = rhs.Halo | Halo,
            Outline = rhs.Outline | Outline,
            Palette = Palette.Union(rhs.Palette, static (_, _, over) => over),
        };
}
