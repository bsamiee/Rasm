using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Chain;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct CellMeans(int Columns, int Rows);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct MosaicCells(int Columns, int Rows);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct MosaicSites(float Pitch, float Exponent, float Randomness, HashSeed Seed);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct HalftonePlates(
    Matrix4x4 Cyan, Matrix4x4 Magenta, Matrix4x4 Yellow, Matrix4x4 Key, Vector4 Luminance, float CrossOnset, uint Spot, uint Separation, uint Papered);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct GlyphRanks(int Glyphs);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct GlyphTiles(Vector4 Luminance, int Columns, int Rows, int Glyphs, uint Coloring, float Saturation, float Jitter, HashSeed Seed);

[SmartEnum<string>]
internal sealed partial class Separation {
    public static readonly Separation Mono = new("mono");
    public static readonly Separation Process = new("process");

    public uint Code => (uint)Map(mono: SeparationCode.Mono, process: SeparationCode.Process);
}

[SmartEnum<string>]
internal sealed partial class MosaicCell {
    public static readonly MosaicCell Square = new("square", static (state, input, context) => {
        double cell = state.Size.Pixels(context.Extent);
        CellGrid grid = CellGrid.Fit(context.Extent, cell, cell);
        return grid.Means(input).Map(PixelPass (means) => new PixelPass.Kernel(
            new PixelKernel<MosaicCells>(new MosaicCells((int)grid.Columns, (int)grid.Rows)), [input, means], context.Extent));
    });
    public static readonly MosaicCell Cellular = new("cellular", static (state, input, context) => new PixelPass.Kernel(
        new PixelKernel<MosaicSites>(new MosaicSites(
            (float)state.Size.Pixels(context.Extent), state.Exponent, state.Randomness, new HashSeed(state.Seed, state.Hold.Period(state.Timing.At(context)), 4u))),
        [input], context.Extent));

    [UseDelegateFromConstructor]
    public partial Fin<PixelPass> Pass(Mosaic state, PixelPass input, PassContext context);
}

[SmartEnum<string>]
internal sealed partial class GlyphColoring {
    public static readonly GlyphColoring Input = new("input");
    public static readonly GlyphColoring Text = new("text");
    public static readonly GlyphColoring PerCell = new("per-cell");

    public uint Code => (uint)Map(input: GlyphColoringCode.Input, text: GlyphColoringCode.Text, perCell: GlyphColoringCode.PerCell);
}

internal sealed record HalftoneScreen(Angle Angle, float U, float V) {
    private const float ChannelScale = 4f;

    public static HalftoneScreen Default { get; } = new(Angle.FromDegrees(45d), 0f, 0f);
    public static HalftoneScreen Cyan { get; } = Default with { U = 0.193f * ChannelScale, V = 0.052f * ChannelScale };
    public static HalftoneScreen Magenta { get; } = Default with { U = 0.052f * ChannelScale, V = 0.193f * ChannelScale };
    public static HalftoneScreen Yellow { get; } = Default with { U = 0f, V = 0.2f * ChannelScale };
    public static HalftoneScreen Key { get; } = Default with { U = 0.1414f * ChannelScale, V = 0.1414f * ChannelScale };

    public Matrix4x4 Frame(double pitch) =>
        new(Matrix3x2.CreateScale((float)(1d / pitch)) * Matrix3x2.CreateRotation((float)Angle.Radians.ToDouble()) * Matrix3x2.CreateTranslation(U, V));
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
                new PixelKernel<HalftonePlates>(new HalftonePlates(
                    state.Cyan.Frame(pitch), state.Magenta.Frame(pitch), state.Yellow.Frame(pitch), state.Key.Frame(pitch), new Vector4(context.Working.Luminance, 0f), state.CrossOnset,
                    (uint)state.Shape.Map(
                        round: SpotFunctionCode.Round, ellipse: SpotFunctionCode.Ellipse, diamond: SpotFunctionCode.Diamond, square: SpotFunctionCode.Square, line: SpotFunctionCode.Line,
                        wavyLine: SpotFunctionCode.WavyLine, cross: SpotFunctionCode.Cross),
                    state.Separation.Code, Convert.ToUInt32(state.Paper.IsSome))),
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
        from glyphs in ProceduralField.Glyphs.Validated(state.Characters, state.Font, state.Size.Pixels(context.Extent))
        let count = new StringInfo(glyphs.Characters).LengthInTextElements
        let tile = int.Max(1, (int)double.Ceiling(glyphs.Cell))
        from strip in PixelExtent.Validated(count * tile, tile)
        from row in PixelExtent.Validated(count, 1)
        from colors in RampLight.Table(RampLight.Lights([state.Text, state.Background], context.Working), context)
        let grid = CellGrid.Fit(context.Extent, glyphs.Cell, glyphs.Cell)
        from means in grid.Means(input)
        let atlas = new PixelPass.Generated(strip, glyphs)
        from inked in new CellGrid(count, 1L).Means(atlas)
        let ranks = new PixelPass.Kernel(new PixelKernel<GlyphRanks>(new GlyphRanks(count)), [inked], row)
        select state.Mode.Mixed(
            input,
            new PixelPass.Kernel(
                new PixelKernel<GlyphTiles>(new GlyphTiles(
                    new Vector4(context.Working.Luminance, 0f), (int)grid.Columns, (int)grid.Rows, count, state.Coloring.Code, state.Saturation, state.Jitter,
                    new HashSeed(state.Seed, state.Hold.Period(state.Timing.At(context)), 5u))),
                [input, atlas, means, ranks, colors], context.Extent),
            1f, []);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CellGrids {
    extension(CellGrid grid) {
        public Fin<PixelPass> Means(PixelPass input) =>
            PixelExtent.Validated((int)grid.Columns, (int)grid.Rows).Map(PixelPass (cells) => new PixelPass.Kernel(
                new PixelKernel<CellMeans>(new CellMeans(cells.Width, cells.Height)), [input], cells));
    }
}
