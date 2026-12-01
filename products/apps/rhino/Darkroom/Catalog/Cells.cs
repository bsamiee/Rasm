using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Encoding;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct CellMeans;

internal readonly record struct MosaicCells;

internal readonly record struct GlyphRanks;

[SmartEnum<string>]
internal sealed partial class Separation {
    public static readonly Separation Mono = new("mono");
    public static readonly Separation Process = new("process");

    public SeparationCode Code => Map(mono: SeparationCode.Mono, process: SeparationCode.Process);
}

[SmartEnum<string>]
internal sealed partial class MosaicCell {
    public static readonly MosaicCell Square = new("square", static (state, input, context) =>
        state.Size.Pixels(context.Extent) switch {
            var cell => CellGrid.Fit(context.Extent, cell, cell).Means(input)
                .Map(PixelPass (means) => new PixelPass.Kernel(new PixelKernel<MosaicCells>(default), [input, means], context.Extent)),
        });
    public static readonly MosaicCell Cellular = new("cellular", static (state, input, context) =>
        (VoronoiNoise.TryCreate(
                NoiseDimensions.Two, NoiseBasis.Perlin.Plain.Noise.Octaves, VoronoiFeature.F1, state.Exponent, state.Randomness, 0f, out VoronoiNoise? noise, out Fault<ImagingReason>? fault)
            ? new NoiseBasis.Voronoi(noise)
            : Fin.Fail<NoiseBasis>(fault)).Map(PixelPass (sites) => new PixelPass.Kernel(
            new PixelKernel<MosaicSites>(new MosaicSites {
                Pitch = (float)state.Size.Pixels(context.Extent), Cells = sites.Parameters, Seed = new HashSeed(state.Seed, state.Hold.Period(state.Timing.At(context)), 4u).Parameters,
            }),
            [input], context.Extent)));

    [UseDelegateFromConstructor]
    public partial Fin<PixelPass> Pass(Mosaic state, PixelPass input, PassContext context);
}

[SmartEnum<string>]
internal sealed partial class GlyphColoring {
    public static readonly GlyphColoring Input = new("input");
    public static readonly GlyphColoring Text = new("text");
    public static readonly GlyphColoring PerCell = new("per-cell");

    public GlyphColoringCode Code => Map(input: GlyphColoringCode.Input, text: GlyphColoringCode.Text, perCell: GlyphColoringCode.PerCell);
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

internal sealed record HalftoneScreen(Angle Angle, float U, float V) {
    private const float ChannelScale = 4f;

    public static HalftoneScreen Default { get; } = new(Angle.FromDegrees(45d), 0f, 0f);
    public static HalftoneScreen Cyan { get; } = Default with { U = 0.193f * ChannelScale, V = 0.052f * ChannelScale };
    public static HalftoneScreen Magenta { get; } = Default with { U = 0.052f * ChannelScale, V = 0.193f * ChannelScale };
    public static HalftoneScreen Yellow { get; } = Default with { U = 0f, V = 0.2f * ChannelScale };
    public static HalftoneScreen Key { get; } = Default with { U = 0.1414f * ChannelScale, V = 0.1414f * ChannelScale };

    public Matrix3x2 Frame(double pitch) =>
        Matrix3x2.CreateScale((float)(1d / pitch)) * Matrix3x2.CreateRotation((float)Angle.Radians.ToDouble()) * Matrix3x2.CreateTranslation(U, V);
}

internal sealed record Halftone(
    SpotFunction Shape, ShortSideLength Size, Separation Separation, HalftoneScreen Cyan, HalftoneScreen Magenta, HalftoneScreen Yellow, HalftoneScreen Key, float CrossOnset,
    Unicolour KeyColor, Option<Unicolour> Paper, BlendingMode Mode) : IPixelStage<Halftone> {
    public static Halftone Default { get; } = new(
        SpotFunction.Round, ShortSideLength.Create(1f / (2f * 2f * 4f) * ReferenceFrame.GreaterSide), Separation.Mono, HalftoneScreen.Cyan, HalftoneScreen.Magenta, HalftoneScreen.Yellow,
        HalftoneScreen.Key, 1f, new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), BlendingMode.Normal);

    public static Fin<Option<PixelPass>> Pass(Halftone state, PixelPass input, PassContext context) =>
        from inks in RampLight.Table(RampLight.Lights(state.KeyColor.Cons(state.Paper.ToSeq()), context.Working), context)
        let pitch = state.Size.Pixels(context.Extent)
        select state.Mode.Mixed(
            input,
            new PixelPass.Kernel(
                new PixelKernel<HalftonePlates>(new HalftonePlates {
                    Cyan = state.Cyan.Frame(pitch), Magenta = state.Magenta.Frame(pitch), Yellow = state.Yellow.Frame(pitch), Key = state.Key.Frame(pitch), Luminance = context.Working.Luminance,
                    CrossOnset = state.CrossOnset, Spot = state.Shape.Code, Separation = state.Separation.Code,
                }),
                [input, inks], context.Extent),
            1f, []);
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
        1f, 0.1f, 0, Timing.Default, Hold.Create(Duration.FromSeconds(6d / 24d)), BlendingMode.Normal);

    public static GlyphCells Binary { get; } = Default with { Characters = " 01" };
    public static GlyphCells Numbers { get; } = Default with { Characters = " 0123456789" };
    public static GlyphCells Arithmetic { get; } = Default with { Characters = " +-*/=<>^%" };
    public static GlyphCells Latin { get; } = Default with { Characters = " ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" };
    public static GlyphCells Mixed { get; } = Default with { Characters = " .:-=+*#%@01xX" };

    public static Seq<(string Name, Func<GlyphCells, GlyphCells> Look)> Looks { get; } = [
        (nameof(Binary), static _ => Binary), (nameof(Numbers), static _ => Numbers), (nameof(Arithmetic), static _ => Arithmetic), (nameof(Latin), static _ => Latin), (nameof(Mixed), static _ => Mixed)];

    public static Fin<Option<PixelPass>> Pass(GlyphCells state, PixelPass input, PassContext context) =>
        from glyphs in ProceduralField.Glyphs.Validated(state.Characters, state.Font.Key, state.Size.Pixels(context.Extent))
        let rows = (glyphs.Elements.Count + glyphs.Columns - 1) / glyphs.Columns
        from grid in PixelExtent.Validated(glyphs.Columns * glyphs.Side, rows * glyphs.Side)
        from row in PixelExtent.Validated(glyphs.Elements.Count, 1)
        from colors in RampLight.Table(RampLight.Lights([state.Text, state.Background], context.Working), context)
        from means in CellGrid.Fit(context.Extent, glyphs.Cell, glyphs.Cell).Means(input)
        let atlas = new PixelPass.Generated(grid, glyphs)
        from inked in new CellGrid(glyphs.Columns, rows).Means(atlas)
        let ranks = new PixelPass.Kernel(new PixelKernel<GlyphRanks>(default), [inked], row)
        select state.Mode.Mixed(
            input,
            new PixelPass.Kernel(
                new PixelKernel<GlyphTiles>(new GlyphTiles {
                    Luminance = context.Working.Luminance, Coloring = state.Coloring.Code, Saturation = state.Saturation, Jitter = state.Jitter, Columns = (uint)glyphs.Columns,
                    Seed = new HashSeed(state.Seed, state.Hold.Period(state.Timing.At(context)), 5u).Parameters,
                }),
                [input, atlas, means, ranks, colors], context.Extent),
            1f, []);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CellGrids {
    extension(CellGrid grid) {
        public Fin<PixelPass> Means(PixelPass input) =>
            PixelExtent.Validated((int)grid.Columns, (int)grid.Rows).Map(PixelPass (cells) => new PixelPass.Kernel(new PixelKernel<CellMeans>(default), [input], cells));
    }
}
