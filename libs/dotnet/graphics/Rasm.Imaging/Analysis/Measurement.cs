using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A measurement that answers with this type of value")]
public interface IMeasurement<T> where T : notnull {
    public Picture.Measured Of(Picture picture);
}

public closed record Measurement {
    [Description("How far a picture lies from a reference, and where it lies furthest")]
    public sealed record Reach(
        Picture Reference, float Quantile, Option<ShortSideLength> Window = default,
        Option<PixelExtent> Analysis = default, Option<UnitRect> Interior = default) : Measurement, IMeasurement<DifferenceReach>;

    public sealed record ChromaticProfile(Gamut Working, Seq<ChromaticBand> Bands) : Measurement, IMeasurement<ChromaProfile>;

    [Description("Darkest and lightest light in each cell of a grid, between two shares of its pixels, and nothing for a cell without a covered pixel")]
    public sealed record Tones(PixelExtent Grid, Gamut Working, float Low, float High) : Measurement, IMeasurement<ReadOnlyMemory2D<Option<LevelRange>>>;

    [Description("One statistic of the light, in every lane or as a color for a statistic of each channel")]
    public sealed record Luminance(FrameStatistic Statistic, Gamut Working) : Measurement, IMeasurement<Vector4>;

    [Description("Light at two shares of the pixels, of the brightest channel without a gamut")]
    public sealed record Percentiles(float Low, float High, Option<Gamut> Working) : Measurement, IMeasurement<LevelRange>;

    [Description("Stops that bring the metered light to middle gray")]
    public sealed record Metering(Color.Metering Meter, Gamut Working) : Measurement, IMeasurement<float>;

    [Description("Pixels in each bin of red, green, blue and luminance")]
    public sealed record Histogram(HistogramScale Scale) : Measurement, IMeasurement<Seq<ReadOnlyMemory<uint>>>;

    [Description("Pixels in each cell of a scope, one plane for each signal it plots")]
    public sealed record Scope(VideoScope Kind) : Measurement, IMeasurement<Seq<ReadOnlyMemory2D<float>>>;

    [Description("Cell of a scope each pixel falls in")]
    public sealed record ScopeCells(VideoScope Kind) : Measurement, IMeasurement<Analysis.ScopeCells>;

    public sealed record Clipping(LevelRange Levels) : Measurement, IMeasurement<ClippedPixels>;

    public sealed record Palette(int Size, Option<Rectangle> Region, Gamut Working) : Measurement, IMeasurement<Seq<PaletteEntry>>;

    public sealed record Lighting(Gamut Working, PixelExtent Analysis, int PaletteSize) : Measurement, IMeasurement<MeasuredLighting>;

    public sealed record Patches(ChartPlacement Placement, Gamut Working) : Measurement, IMeasurement<ChartSamples>;

    public sealed record Comparison(Picture Reference) : Measurement, IMeasurement<PictureComparison>;

    public sealed record Temperature(Gamut Working, Option<Rectangle> Region) : Measurement, IMeasurement<Wacton.Unicolour.Temperature>;

    public Picture.Measured Of(Picture picture) => new(picture, this);
}

[Description("Region whose mean color is taken, each pixel weighed by a power of its light and of its chroma")]
public sealed record ChromaticBand(UnitRect Region) {
    public float Gain { get; init; } = 1f;
    public float LumaPower { get; init; }
    public float ChromaPower { get; init; }
    public float Offset { get; init; }
}

public sealed record DifferenceReach(UnitPoint Place, float Quantile, float Peak, float Mean);

public sealed record ChromaProfile(float MeanChroma, Seq<Vector3> Bands);

public sealed record ClippedPixels(ImmutableArray<int> Below, ImmutableArray<int> Above) {
    public int Eligible { get; init; }
    public int BelowAny { get; init; }
    public int AboveAny { get; init; }
}

public sealed record ScopeCells(PixelExtent Plot, ReadOnlyMemory2D<Vector4> Cells) {
    private Vector2 Whole => new(Cells.Width, Cells.Height);

    public int At(UnitPoint place, int plane) {
        Vector2 pixel = Vector2.Min(Vector2.Truncate(place.Vector * Whole), Whole - Vector2.One);
        return (int)Cells.Span[(int)pixel.Y, (int)pixel.X][plane];
    }

    [Description("Parts of the picture whose pixels fall in one cell, looked for between two columns where a scope keeps the columns of the picture")]
    public Seq<UnitRect> Parts(int cell, int plane, Option<(int First, int End)> columns = default) {
        (int first, int end) = columns.IfNone((0, Cells.Width));
        return toSeq(from row in Enumerable.Range(0, Cells.Height)
                     from run in Enumerable.Range(first, end - first).Where(column => Cells.Span[row, column][plane] == cell)
                         .Select(static (column, position) => (Gap: column - position, Column: column)).GroupBy(static hit => hit.Gap, static hit => hit.Column)
                     select new UnitRect(UnitPoint.Clamped(new Vector2(run.First(), row) / Whole), UnitPoint.Clamped(new Vector2(run.Last() + 1, row + 1) / Whole))).Strict();
    }
}

public sealed record PictureComparison(double Psnr, Option<double> Nrmse, PixelFrame Difference);
