using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Mosaic : IEffect<Mosaic>, IDomains<Mosaic> {
    public static Seq<DomainRule<Mosaic>> Domains { get; } = [
        DomainRule.Of(static (Mosaic state) => state.Size, static _ => Scale.Free with { Usual = Some((0.002d, 0.08d)) }),
    ];

    public sealed record Square : Mosaic;

    public sealed record Cellular(
        [property: Description("Exponent of the Minkowski distance to each site, 2 measuring straight-line distance")][property: Range(0f, float.MaxValue, MinimumIsExclusive = true)]
        float Exponent = 2f,
        [property: Description("0 places sites on a square lattice, 1 scatters each across its cell")][property: Range(0f, 1f)] float Randomness = 1f,
        int Seed = 0) : Mosaic {
        public EffectClock Clock { get; init; } = EffectClock.Default with { Pace = 0f };
        public Hold Hold { get; init; } = Hold.MinValue;
    }

    [Description("Side of each square cell, or spacing of cellular sites")]
    public ShortSideLength Size { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(9.6d));

    public static Mosaic Default { get; } = new Square();

    public EffectNeeds Needs
        => this switch {
            Square => EffectNeeds.None,
            Cellular { Clock: var clock } => clock.Needs,
        };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this switch {
            _ when (float)Size is 0f => Fault.Of(ImagingReason.Range, Size),
            Square => Some<EffectResult>(new PixelPass.Generated(context.Extent, new ProceduralField.MosaicCells(input, Size.Pixels(context.Extent)))),
            Cellular cellular => VoronoiNoise.TryCreate(
                NoiseDimensions.Two, NoiseBasis.Perlin.Plain.Noise.Octaves, VoronoiFeature.F1, cellular.Exponent, cellular.Randomness, 0f, out VoronoiNoise? sites, out Fault<ImagingReason>? fault)
                ? Some<EffectResult>(new PixelPass.Generated(context.Extent, new ProceduralField.MosaicSites(
                    input, (float)Size.Pixels(context.Extent), new NoiseBasis.Voronoi(sites), HashSeed.Of(NoiseSequence.Mosaic, cellular.Seed, cellular.Hold.Period(cellular.Clock.At(context))))))
                : fault,
        };
}

public sealed record Posterize(
    [property: Range(2, 256)][property: Description("Levels each color channel rounds to")] int Levels = 9,
    [property: Description("0 posterizes each channel alone, 1 keeps the hue of each light")] float RetainHue = 0f,
    [property: Description("Ordered dither added before rounding, in steps of one level")] float DitherStrength = 0f) : IEffect<Posterize>, IDomains<Posterize> {
    public static Seq<DomainRule<Posterize>> Domains { get; } = [
        DomainRule.Of(static (Posterize state) => state.Levels, static _ => Scale.Count.Within(2d, 256d) with { Usual = Some((2d, 24d)) }),
    ];

    public static Posterize Default { get; } = new();

    [Description("Side of one ordered dither cell, one pixel unless set")]
    public Option<ShortSideLength> DitherCell { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from levels in Quantizer.Validated(Levels)
           from scheme in QuantizationScheme.Posterized.Validated(levels, DitherStrength, RetainHue, DitherCell.Map(cell => (float)cell.Pixels(context.Extent)).IfNone(1f))
           select Some<EffectResult>(new PixelPass.Quantized(input, scheme));
}

public sealed record PaletteReduction(
    [property: Description("Colors the palette derives from the picture, held to the quantizer's bounds, and none for its most")] Option<int> Colors,
    Dither Method,
    [property: Description("0 maps each light to its nearest palette color, 1 dithers at the method's full strength")] float DitherStrength = 1f) : IEffect<PaletteReduction>, IDomains<PaletteReduction> {
    public static Seq<DomainRule<PaletteReduction>> Domains { get; } = [
        DomainRule.Of(static (PaletteReduction state) => state.DitherStrength, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
    ];

    public static PaletteReduction Default { get; } = new(None, Dither.FloydSteinberg);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Some<EffectResult>(new PixelPass.Quantized(input, new QuantizationScheme.Palette(new PaletteSource.Reduced(Colors), Method, DitherStrength)));
}

public sealed record PaletteMapping(
    Seq<Unicolour> Palette,
    Dither Method,
    [property: Description("0 maps each light to its nearest palette color, 1 dithers at the method's full strength")] float DitherStrength = 1f) : IEffect<PaletteMapping>, IDomains<PaletteMapping> {
    public static Seq<DomainRule<PaletteMapping>> Domains { get; } = [
        DomainRule.Of(static (PaletteMapping state) => state.DitherStrength, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
    ];

    public static PaletteMapping Default { get; } = new([Css.Black, Css.Red, Css.Lime, Css.Blue, Css.Yellow, Css.Magenta, Css.Cyan, Css.White], Dither.FloydSteinberg);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => context.Table(Palette).Map(lights => Some<EffectResult>(new PixelPass.Quantized(input, new QuantizationScheme.Palette(new PaletteSource.Mapped(lights), Method, DitherStrength))));
}

public sealed record Halftone(
    SpotFunction Shape,
    [property: Description("Distance between neighboring dots of each screen")] ShortSideLength Size,
    [property: Description("Mono prints luminance on the key plate alone, process splits color over four inks")] Separation Separation,
    HalftoneScreen Cyan,
    HalftoneScreen Magenta,
    HalftoneScreen Yellow,
    HalftoneScreen Key,
    [property: Description("Ink level past which each plate adds dots crossed at a right angle, 1 for none")] float CrossOnset,
    [property: Description("Color the key plate prints")] Unicolour KeyColor,
    [property: Description("Color under the inks, and none prints over the picture")] Option<Unicolour> Paper) : IEffect<Halftone>, IDomains<Halftone> {
    public static Seq<DomainRule<Halftone>> Domains { get; } = [
        DomainRule.Of(static (Halftone state) => state.Size, static _ => Scale.Free with { Usual = Some((0.005d, 0.08d)) }),
    ];

    public static Halftone Default { get; } = new(
        SpotFunction.Round, ShortSideLength.Create(PixelExtent.Reference.Share(120d)), Separation.Mono, HalftoneScreen.Cyan, HalftoneScreen.Magenta, HalftoneScreen.Yellow, HalftoneScreen.Key, 1f,
        Css.Black, Css.White);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from pitch in Fault.Unless(Size > 0f, ImagingReason.Range, Size)
           select Some<EffectResult>(new PixelPass.Generated(context.Extent, new ProceduralField.Halftone(
               input, Cyan, Magenta, Yellow, Key, Size.Pixels(context.Extent), CrossOnset, Shape, Separation, KeyColor, Paper, context.Encoding)));
}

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
    int Seed) : IEffect<GlyphCells>, IDomains<GlyphCells> {
    public static Seq<DomainRule<GlyphCells>> Domains { get; } = [
        DomainRule.Of(static (GlyphCells state) => state.Size, static _ => Scale.Free with { Usual = Some((0.01d, 0.08d)) }),
    ];

    public static GlyphCells Default { get; } = new(" .:-=+*#%@", GlyphFont.Menlo, ShortSideLength.Create(1f / 24f), GlyphColoring.Input, Css.White, Css.Black, 1f, 0.1f, 0);

    public static GlyphCells Binary { get; } = Default with { Characters = " 01" };
    public static GlyphCells Numbers { get; } = Default with { Characters = " 0123456789" };
    public static GlyphCells Arithmetic { get; } = Default with { Characters = " +-*/=<>^%" };
    public static GlyphCells Latin { get; } = Default with { Characters = " ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" };
    public static GlyphCells Mixed { get; } = Default with { Characters = " .:-=+*#%@01xX" };

    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.Create(NodaTime.Duration.FromSeconds(0.25d));

    public EffectNeeds Needs => Jitter is 0f && Coloring != GlyphColoring.PerCell ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => ProceduralField.Glyphs.Validated(Characters, Font.Key, Size.Pixels(context.Extent)).Map(glyphs => Some<EffectResult>(
            new PixelPass.Generated(context.Extent, new ProceduralField.GlyphTiles(
                input, glyphs, Coloring, Saturation, Jitter, Text, Background, context.Encoding, HashSeed.Of(NoiseSequence.GlyphCells, Seed, Hold.Period(Clock.At(context)))))));
}
