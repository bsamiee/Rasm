using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Mosaic : IEffect<Mosaic>, IDomains<Mosaic> {
    public sealed record Square : Mosaic;

    public sealed record Cellular(
        [property: Description("Exponent of the Minkowski distance to each site, 2 measuring straight-line distance")][property: Range(0f,
            float.MaxValue, MinimumIsExclusive = true)]
        float Exponent = 2f,
        [property: Description("0 places sites on a square lattice, 1 scatters each across its cell")][property: Range(0f, 1f)] float Randomness = 1f,
        int Seed = 0) : Mosaic {
        public EffectClock Clock { get; init; } = EffectClock.Default with { Pace = 0f, Hold = Hold.MinValue };
    }

    public static Seq<DomainRule<Mosaic>> Domains { get; } = [
        DomainRule.Of(static (Mosaic state) => state.Size, static _ => Scale.Free with { Usual = Some((0.002d, 0.08d)) }),
    ];

    [Description("Side of each square cell, or spacing of cellular sites")]
    public ShortSideLength Size { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(24d));

    [Description("Width of the joint between adjacent tiles")]
    public Option<ShortSideLength> Grout { get; init; }

    public Unicolour GroutColor { get; init; } = Css.Black;

    [Description("Width of the beveled rim of a tile")]
    public Option<ShortSideLength> Bevel { get; init; }

    [Description("Direction of the light along the tile surface")]
    public Angle Lighting { get; init; } = Angle.FromDegrees(-45d);

    [Description("Change in exposure across the beveled rim in stops")]
    public float Relief { get; init; } = 0.65f;

    public static Mosaic Default { get; } = new Square();

    public EffectNeeds Needs
        => this switch {
            Square => EffectNeeds.None,
            Cellular { Clock: var clock } => clock.Reseeding,
        };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from size in Fault.Unless(Size > 0f && float.IsFinite((float)Lighting.Radians) && float.IsFinite(Relief), ImagingReason.Range, (Size, Lighting, Relief))
           let pitch = Size.Pixels(context.Extent)
           let heading = float.SinCos((float)Lighting.Radians)
           let light = new Vector2(heading.Cos, heading.Sin) * Relief
           let grout = (float)Grout.Pixels(context.Extent)
           let bevel = (float)Bevel.Pixels(context.Extent)
           from field in this switch {
               Square => Fin.Succ<ProceduralField>(new ProceduralField.MosaicCells(input, pitch, grout, bevel, light, GroutColor, context.Encoding)),
               Cellular cellular => VoronoiNoise.TryCreate(
                   NoiseDimensions.Two, NoiseBasis.Perlin.Plain.Noise.Octaves, VoronoiFeature.F1, cellular.Exponent,
                   cellular.Randomness, 0f, out VoronoiNoise? sites, out Fault<ImagingReason>? fault)
                   ? new ProceduralField.MosaicSites(
                       input, (float)pitch, new NoiseBasis.Voronoi(sites), HashSeed.Of<ProceduralField.MosaicSites>(cellular.Seed, cellular.Clock.At(context).Period),
                       grout, bevel, light, GroutColor, context.Encoding)
                   : fault,
           }
           select Some(context.Picture(field));
}

public sealed record Posterize(
    [property: Description("Levels each color channel rounds to")] int Levels = 9,
    [property: Description("0 posterizes each channel alone, 1 keeps the hue of each light")] float RetainHue = 0f,
    [property: Description("Ordered dither added before rounding, in steps of one level")] float DitherStrength = 0f) : IEffect<Posterize>, IDomains<Posterize> {
    public static Seq<DomainRule<Posterize>> Domains { get; } = [
        DomainRule.Of(static (Posterize state) => state.Levels, static _ => Scale.Count.Above(2d) with { Usual = Some((2d, 24d)) }),
    ];

    public static Posterize Default { get; } = new();

    [Description("Side of one ordered dither cell, one pixel unless set")]
    public Option<ShortSideLength> DitherCell { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from levels in Quantizer.Validated(Levels)
           from scheme in QuantizationScheme.Posterized.Validated(levels, DitherStrength, RetainHue, DitherCell.Map(cell => (float)cell.Pixels(context.Extent)).IfNone(1f))
           select Some<EffectResult>(new PixelPass.Quantized(input, scheme with { Encoding = context.Signal }));
}

public sealed record PaletteReduction(
    [property: Description("Colors the palette derives from the picture, held to the quantizer's bounds, and none for its most")] Option<int> Colors,
    Dither Method,
    [property: Description("0 maps each light to its nearest palette color, 1 dithers at the method's full strength")]
        float DitherStrength = 1f) : IEffect<PaletteReduction>, IDomains<PaletteReduction> {
    public static Seq<DomainRule<PaletteReduction>> Domains { get; } = [
        DomainRule.Of(static (PaletteReduction state) => state.DitherStrength, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
    ];

    public static PaletteReduction Default { get; } = new(Some(16), Dither.FloydSteinberg);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Fault.Unless(DitherStrength is >= 0f and < float.PositiveInfinity, ImagingReason.Range, DitherStrength)
            .Map(_ => Some<EffectResult>(new PixelPass.Quantized(input, new QuantizationScheme.Palette(
                new PaletteSource.Reduced(Colors), Method, DitherStrength, Clock.At(context).Period))));
}

public sealed record PaletteMapping(
    Seq<Unicolour> Palette,
    Dither Method,
    [property: Description("0 maps each light to its nearest palette color, 1 dithers at the method's full strength")]
        float DitherStrength = 1f) : IEffect<PaletteMapping>, IDomains<PaletteMapping> {
    public static Seq<DomainRule<PaletteMapping>> Domains { get; } = [
        DomainRule.Of(static (PaletteMapping state) => state.DitherStrength, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
    ];

    public static PaletteMapping Lithograph { get; } = new([
        new(ColourSpace.Rgb, 0.13d, 0.14d, 0.17d), new(ColourSpace.Rgb, 0.25d, 0.39d, 0.47d), new(ColourSpace.Rgb, 0.48d, 0.51d, 0.38d),
        new(ColourSpace.Rgb, 0.67d, 0.32d, 0.26d), new(ColourSpace.Rgb, 0.78d, 0.60d, 0.34d), new(ColourSpace.Rgb, 0.94d, 0.90d, 0.81d),
    ], Dither.FloydSteinberg);

    public static PaletteMapping Cyanotype { get; } = new([
        new(ColourSpace.Rgb, 0.06d, 0.15d, 0.24d), new(ColourSpace.Rgb, 0.12d, 0.32d, 0.47d), new(ColourSpace.Rgb, 0.37d, 0.59d, 0.71d),
        new(ColourSpace.Rgb, 0.73d, 0.82d, 0.84d), new(ColourSpace.Rgb, 0.96d, 0.94d, 0.85d),
    ], Dither.FloydSteinberg);

    public static PaletteMapping Primaries { get; } = new([Css.Black, Css.Red, Css.Lime, Css.Blue, Css.Yellow, Css.Magenta, Css.Cyan, Css.White], Dither.FloydSteinberg);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public static PaletteMapping Default => Lithograph;

    public EffectNeeds Needs => Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from strength in Fault.Unless(DitherStrength is >= 0f and < float.PositiveInfinity, ImagingReason.Range, DitherStrength)
           from lights in context.Table(Palette)
           select Some<EffectResult>(new PixelPass.Quantized(input, new QuantizationScheme.Palette(
               new PaletteSource.Mapped(lights), Method, DitherStrength, Clock.At(context).Period)));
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
        SpotFunction.Round, ShortSideLength.Create(PixelExtent.Reference.Share(8d)), Separation.Mono, HalftoneScreen.Cyan,
        HalftoneScreen.Magenta, HalftoneScreen.Yellow, HalftoneScreen.Default, 1f,
        Css.Black, Css.White);

    [Range(0f, 0.25f)]
    [Description("Increase in covered area when the plate prints a 50 percent tint")]
    public float DotGain { get; init; } = 0.06f;

    [Range(0f, 1f)]
    [Description("Share of neutral ink replaced with the black plate")]
    public float BlackReplacement { get; init; } = 1f;

    [Range(1f, 4f)]
    [Description("Maximum total ink coverage, with 3 permitting 300 percent coverage over the four plates")]
    public float InkLimit { get; init; } = 3f;

    [Range(0f, float.MaxValue, MinimumIsExclusive = true)]
    [Description("Exponent applied to the ink demand on each plate, with larger values opening the midtones")]
    public float InkGamma { get; init; } = 1f;

    [Description("Color of a solid of the cyan plate over white paper")]
    public Unicolour CyanInk { get; init; } = new(ColourSpace.RgbLinear, 0.0015d, 0.3535d, 0.772d);

    [Description("Color of a solid of the magenta plate over white paper")]
    public Unicolour MagentaInk { get; init; } = new(ColourSpace.RgbLinear, 0.7977d, 0.004d, 0.2162d);

    [Description("Color of a solid of the yellow plate over white paper")]
    public Unicolour YellowInk { get; init; } = new(ColourSpace.RgbLinear, 1d, 0.8512d, 0.0015d);

    public static Halftone Process { get; } = Default with { Separation = Separation.Process };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from pitch in Fault.Unless(Size > 0f, ImagingReason.Range, Size)
           from inks in Fault.Unless(DotGain is >= 0f and <= 0.25f && BlackReplacement is >= 0f and <= 1f && InkLimit is >= 1f and <= 4f
               && InkGamma is > 0f and < float.PositiveInfinity && CrossOnset is >= 0f and <= 1f, ImagingReason.Range, (DotGain, BlackReplacement, InkLimit, InkGamma, CrossOnset))
           let canvas = context.Window.Map(static region => region.Extent).IfNone(context.Extent)
           let centerOffset = context.Window.Map(region => new Vector2(region.Origin.X, region.Origin.Y)
               + new Vector2(context.Extent.Width - canvas.Width, context.Extent.Height - canvas.Height) * 0.5f).IfNone(Vector2.Zero)
           let linear = context.Decoded(input)
           let screened = context.Field(new ProceduralField.Halftone(
               linear, Cyan, Magenta, Yellow, Key, Size.Pixels(canvas), CrossOnset, Shape, Separation, KeyColor, Paper,
               new ColorEncoding(context.Working, new Transfer.Linear())) {
               DotGain = DotGain, BlackReplacement = BlackReplacement, InkLimit = InkLimit, InkGamma = InkGamma, CenterOffset = centerOffset,
               CyanInk = CyanInk, MagentaInk = MagentaInk, YellowInk = YellowInk,
           })
           select Some<EffectResult>(context.Encoded(screened));
}

public sealed record GlyphCells(
    [property: Description("Graphemes drawn, each cell taking the one whose rank by ink matches its brightness")] string Characters,
    [property: Description("Side of each glyph cell")] ShortSideLength Size,
    GlyphColoring Coloring,
    [property: Description("Glyph color under text coloring")] Unicolour Text,
    [property: Description("Color behind each glyph")] Unicolour Background,
    [property: Description("0 draws gray glyphs under per-cell coloring, 1 glyphs of fully random color")] float Saturation,
    [property: Description("Span of the random shift of each cell's brightness before it picks a glyph")] float Jitter,
    int Seed) : IEffect<GlyphCells>, IDomains<GlyphCells> {
    public static Seq<DomainRule<GlyphCells>> Domains { get; } = [
        DomainRule.Of(static (GlyphCells state) => state.Size, static _ => Scale.Free with { Usual = Some((0.01d, 0.08d)) }),
        DomainRule.Of(static (GlyphCells state) => state.Saturation, static _ => Scale.Percent),
        DomainRule.Of(static (GlyphCells state) => state.Jitter, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 1d)) }),
        DomainRule.Of(static (GlyphCells state) => state.FollowEdges, static _ => Scale.Percent),
    ];

    public static GlyphCells Default { get; } =
        new(" .:-=+*#%@", ShortSideLength.Create(1f / 29f), GlyphColoring.Input, Css.White, new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d, 0.65d), 1f, 0f, 0) {
            Aspect = Some(Factor.Unit),
        };

    [Description("PostScript name of an installed font face. Leave unset for the host's monospaced font")]
    public Option<string> Font { get; init; }

    [Description("Ratio of glyph cell width to height, and none uses the font's advance and line height")]
    public Option<Factor> Aspect { get; init; }

    [Range(0f, 1f)]
    [Description("Share of the local edge angle by which the characters rotate")]
    public float FollowEdges { get; init; }

    public static GlyphCells Binary { get; } = Default with { Characters = " 01" };
    public static GlyphCells Numbers { get; } = Default with { Characters = " 0123456789" };
    public static GlyphCells Arithmetic { get; } = Default with { Characters = " +-*/=<>^%" };
    public static GlyphCells Latin { get; } = Default with { Characters = " ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" };
    public static GlyphCells Mixed { get; } = Default with { Characters = " .:-=+*#%@01xX" };

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(0.25d)) };

    public EffectNeeds Needs => Jitter is 0f && Coloring != GlyphColoring.PerCell ? EffectNeeds.None : Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from valid in Fault.Unless(
               FollowEdges is >= 0f and <= 1f && Saturation is >= 0f and <= 1f && Jitter is >= 0f and < float.PositiveInfinity,
               ImagingReason.Range, (FollowEdges, Saturation, Jitter))
           from glyphs in ProceduralField.Glyphs.Validated(Characters, Size.Pixels(context.Extent), Font)
           select Some(context.Picture(new ProceduralField.GlyphTiles(
               input, glyphs, Coloring, Saturation, Jitter, Text, Background, context.Encoding, HashSeed.Of<GlyphCells>(Seed, Clock.At(context).Period)) {
               FollowEdges = FollowEdges, Aspect = Aspect.Map(static aspect => (float)aspect),
           }));
}
