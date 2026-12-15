using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Wacton.Unicolour;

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
    string Characters, GlyphFont Font, ShortSideLength Size, GlyphColoring Coloring, Unicolour Text, Unicolour Background, float Saturation, float Jitter, int Seed, BlendingMode Mode)
    : IEffect<GlyphCells> {
    public static GlyphCells Default { get; } = new(
        " .:-=+*#%@", GlyphFont.Menlo, ShortSideLength.Create(1f / 24f), GlyphColoring.Input, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d),
        1f, 0.1f, 0, BlendingMode.Normal);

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
