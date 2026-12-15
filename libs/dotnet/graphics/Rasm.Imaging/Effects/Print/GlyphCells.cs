using System.ComponentModel;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Effects.Print;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GlyphFont {
    public static readonly GlyphFont Menlo = new("Menlo-Regular");
    public static readonly GlyphFont Monaco = new("Monaco");
    public static readonly GlyphFont Courier = new("Courier");
    public static readonly GlyphFont AndaleMono = new("AndaleMono");
    public static readonly GlyphFont Helvetica = new("Helvetica");
    public static readonly GlyphFont TimesNewRoman = new("TimesNewRomanPSMT");
    public static readonly GlyphFont SnellRoundhand = new("SnellRoundhand");
    public static readonly GlyphFont Zapfino = new("Zapfino");
}

public sealed record GlyphCells(
    [property: Description("Graphemes drawn, each cell taking the one whose rank by ink matches its brightness")] string Characters,
    GlyphFont Font,
    [property: Description("Side of each glyph cell")] ShortSideLength Size,
    GlyphColoring Coloring,
    [property: Description("Glyph color under text coloring")] Unicolour Text,
    [property: Description("Color behind each glyph")] Unicolour Background,
    [property: Description("0 draws gray glyphs under per-cell coloring, 1 glyphs of fully random color")] float Saturation,
    [property: Description("Span of the random shift of each cell's brightness before it picks a glyph")] float Jitter,
    int Seed,
    BlendingMode Mode) : IEffect<GlyphCells> {
    public static GlyphCells Default { get; } = new(" .:-=+*#%@", GlyphFont.Menlo, ShortSideLength.Create(1f / 24f), GlyphColoring.Input, Css.White, Css.Black, 1f, 0.1f, 0, BlendingMode.Normal);

    public static GlyphCells Binary { get; } = Default with { Characters = " 01" };
    public static GlyphCells Numbers { get; } = Default with { Characters = " 0123456789" };
    public static GlyphCells Arithmetic { get; } = Default with { Characters = " +-*/=<>^%" };
    public static GlyphCells Latin { get; } = Default with { Characters = " ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" };
    public static GlyphCells Mixed { get; } = Default with { Characters = " .:-=+*#%@01xX" };

    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.Create(NodaTime.Duration.FromSeconds(0.25d));

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => ProceduralField.Glyphs.Validated(Characters, Font.Key, Size.Pixels(context.Extent)).Map(glyphs => Mode.Mixed(
            input,
            new PixelPass.Generated(context.Extent, new ProceduralField.GlyphTiles(
                input, glyphs, Coloring, Saturation, Jitter, Text, Background, context.Encoding, HashSeed.Of(NoiseStream.GlyphCells, Seed, Hold.Period(Clock.At(context))))),
            1f,
            []));
}
