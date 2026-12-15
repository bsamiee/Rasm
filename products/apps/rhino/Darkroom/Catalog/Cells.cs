using Darkroom.Chain;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class MosaicCell {
    public static readonly MosaicCell Square = new("square", static (state, input, context) =>
        new PixelPass.Generated(context.Extent, new ProceduralField.MosaicCells(input, state.Size.Pixels(context.Extent))));
    public static readonly MosaicCell Cellular = new("cellular", static (state, input, context) =>
        (VoronoiNoise.TryCreate(
                NoiseDimensions.Two, NoiseBasis.Perlin.Plain.Noise.Octaves, VoronoiFeature.F1, state.Exponent, state.Randomness, 0f, out VoronoiNoise? noise, out Fault<ImagingReason>? fault)
            ? new NoiseBasis.Voronoi(noise)
            : Fin.Fail<NoiseBasis>(fault)).Map(PixelPass (sites) => new PixelPass.Generated(context.Extent, new ProceduralField.MosaicSites(
            input, (float)state.Size.Pixels(context.Extent), sites, NoiseSequence.Mosaic.Seed(state.Seed, state.Hold.Period(state.Timing.At(context)))))));

    [UseDelegateFromConstructor]
    public partial Fin<PixelPass> Pass(Mosaic state, PixelPass input, PassContext context);
}

[SmartEnum<string>]
internal sealed partial class GlyphFont {
    public static readonly GlyphFont Menlo = new("Menlo-Regular");
    public static readonly GlyphFont Monaco = new("Monaco");
    public static readonly GlyphFont Courier = new("Courier");
    public static readonly GlyphFont AndaleMono = new("AndaleMono");
    public static readonly GlyphFont Helvetica = new("Helvetica");
    public static readonly GlyphFont TimesNewRoman = new("TimesNewRomanPSMT");
    public static readonly GlyphFont SnellRoundhand = new("SnellRoundhand");
    public static readonly GlyphFont Zapfino = new("Zapfino");
}

internal sealed record Halftone(
    SpotFunction Shape, ShortSideLength Size, Separation Separation, HalftoneScreen Cyan, HalftoneScreen Magenta, HalftoneScreen Yellow, HalftoneScreen Key, float CrossOnset,
    Unicolour KeyColor, Option<Unicolour> Paper, BlendingMode Mode) : IPixelStage<Halftone> {
    public static Halftone Default { get; } = new(
        SpotFunction.Round, ShortSideLength.Create(1f / (2f * 2f * 4f) * ReferenceFrame.GreaterSide), Separation.Mono, HalftoneScreen.Cyan, HalftoneScreen.Magenta, HalftoneScreen.Yellow,
        HalftoneScreen.Key, 1f, new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), BlendingMode.Normal);

    public static Fin<Option<PixelPass>> Pass(Halftone state, PixelPass input, PassContext context)
        => state.Mode.Mixed(input, new PixelPass.Generated(context.Extent, new ProceduralField.Halftone(
            input, state.Cyan, state.Magenta, state.Yellow, state.Key, state.Size.Pixels(context.Extent), state.CrossOnset, state.Shape, state.Separation, state.KeyColor, state.Paper,
            context.Encoding)), 1f, []);
}

internal sealed record Mosaic(MosaicCell Cell, ShortSideLength Size, float Exponent, float Randomness, int Seed, Timing Timing, Hold Hold) : IPixelStage<Mosaic> {
    public static Mosaic Default { get; } = new(
        MosaicCell.Square, ShortSideLength.Create(0.1f * 0.05f * ReferenceFrame.GreaterSide), NoiseBasis.Voronoi.Default.Noise.Exponent, NoiseBasis.Voronoi.Default.Noise.Randomness, 0,
        Timing.Default with { Pace = 0f }, Hold.MinValue);

    public static Fin<Option<PixelPass>> Pass(Mosaic state, PixelPass input, PassContext context) => state.Cell.Pass(state, input, context).Map(static pass => Some(pass));
}

internal sealed record GlyphCells(
    string Characters, GlyphFont Font, ShortSideLength Size, GlyphColoring Coloring, Unicolour Text,
    Unicolour Background, float Saturation, float Jitter, int Seed, Timing Timing, Hold Hold, BlendingMode Mode)
    : IPixelStage<GlyphCells> {
    public static GlyphCells Default { get; } = new(
        " .:-=+*#%@", GlyphFont.Menlo, ShortSideLength.Create(1f / 24f), GlyphColoring.Input, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d),
        1f, 0.1f, 0, Timing.Default, Hold.Create(NodaTime.Duration.FromSeconds(6d / 24d)), BlendingMode.Normal);

    public static GlyphCells Binary { get; } = Default with { Characters = " 01" };
    public static GlyphCells Numbers { get; } = Default with { Characters = " 0123456789" };
    public static GlyphCells Arithmetic { get; } = Default with { Characters = " +-*/=<>^%" };
    public static GlyphCells Latin { get; } = Default with { Characters = " ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" };
    public static GlyphCells Mixed { get; } = Default with { Characters = " .:-=+*#%@01xX" };

    public static Seq<(string Name, Func<GlyphCells, GlyphCells> Look)> Looks { get; } = [
        (nameof(Binary), static _ => Binary), (nameof(Numbers), static _ => Numbers), (nameof(Arithmetic), static _ => Arithmetic), (nameof(Latin), static _ => Latin), (nameof(Mixed), static _ => Mixed)];

    public static Fin<Option<PixelPass>> Pass(GlyphCells state, PixelPass input, PassContext context)
        => ProceduralField.Glyphs.Validated(state.Characters, state.Font.Key, state.Size.Pixels(context.Extent)).Map(glyphs => state.Mode.Mixed(
            input, new PixelPass.Generated(context.Extent, new ProceduralField.GlyphTiles(
                input, glyphs, state.Coloring, state.Saturation, state.Jitter, state.Text, state.Background, context.Encoding,
                NoiseSequence.GlyphCells.Seed(state.Seed, state.Hold.Period(state.Timing.At(context))))),
            1f, []));
}
