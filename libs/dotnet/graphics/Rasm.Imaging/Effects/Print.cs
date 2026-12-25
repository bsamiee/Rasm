using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using static Rasm.Imaging.Media.MediaTypes;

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
    [property: Description("Inks, plates, press and stock")] Print_process Process,
    [property: Description("Distance between neighboring dots of the first plate")] ShortSideLength Size) : IEffect<Halftone>, IDomains<Halftone> {
    public static Seq<DomainRule<Halftone>> Domains { get; } = [
        DomainRule.Of(static (Halftone state) => state.Size, static _ => Scale.Free with { Usual = Some((0.005d, 0.08d)) }),
    ];

    public static Halftone Default { get; } = new(print_process_newsprint with { count = 1u }, ShortSideLength.Create(PixelExtent.Reference.Share(8d)));
    public static Halftone Newsprint { get; } = Default with { Process = print_process_newsprint };
    public static Halftone Offset { get; } = Default with { Process = print_process_offset };
    public static Halftone Risograph { get; } = Default with { Process = print_process_risograph.Screened(static screen => screen with { ruling = 75f, lattice = screen_lattice_square, mark = screen_mark_round, grain = default }) };
    public static Halftone ScreenPrint { get; } = Default with { Process = print_process_screen_print };

    [Description("Mark every plate prints in place of its own")]
    public Option<Screen_mark> Mark { get; init; }

    [Description("Times the grains of a screen push each other apart")]
    [Range(1, 32)] public int Rounds { get; init; } = 6;

    public static Halftone Lines { get; } = Default with { Mark = Some(screen_mark_line) };
    public static Halftone CrossedLines { get; } = Default with { Mark = Some(screen_mark_crossed_lines) };
    public static Halftone Stars { get; } = Default with { Mark = Some(screen_mark_star) };

    [Description("Colors on white that take the place of the plates' own inks, first plate first")]
    public Seq<Unicolour> Inks { get; init; }

    [Description("Color of the sheet in place of the stock's own")]
    public Option<Unicolour> Paper { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        PixelExtent canvas = context.Window.Map(static region => region.Extent).IfNone(context.Extent);
        Vector2 origin = context.Window.Map(static region => new Vector2(region.Origin.X, region.Origin.Y)).IfNone(Vector2.Zero);
        ColorEncoding light = ColorMetadata.LinearSrgb.Encoding;
        float ruling = Process.plates[0].screen.ruling;
        float texel = (float)(UnitsNet.Length.FromInches(1m).Meters.ToDouble() / (ruling * Size.Pixels(canvas)));
        Print_process inked = Mark.Fold(Process, static (held, mark) => held.Screened(screen => screen with { mark = mark })).Inked(Inks.Map(ink => light.Gamut.Linear(ink).AsVector3())) with { texel_size = texel };
        return from valid in Fault.Unless(float.IsNormal(texel) && texel > 0f && Process.count is >= 1u and <= (uint)Print_limit.plates && Rounds is >= 1 and <= 32, ImagingReason.Range, (Size, ruling, Process.count, Rounds))
               let process = Paper.Map(paper => light.Gamut.Linear(paper).AsVector3()).Fold(inked, static (held, paper) => held.On(paper))
               let corner = (origin - new Vector2(canvas.Width, canvas.Height) / 2f) * texel
               select Some<EffectResult>(new PixelPass.Positional(input.Converted(context.Encoding, light), new PositionalOperation.Halftone(process, corner, Rounds)).Converted(light, context.Encoding));
    }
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
