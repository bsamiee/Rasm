using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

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

[Description("A value to read from pictures, with every measurement it takes. Readings combine into one, which a renderer takes in one pass")]
public sealed record Reading<T> : K<Reading, T> {
    private readonly Func<Func<Picture.Measured, Option<object>>, Fin<T>> _value;

    internal Reading(Seq<Picture.Measured> measured, Func<Func<Picture.Measured, Option<object>>, Fin<T>> value) => (Measured, _value) = (measured, value);

    public Seq<Picture.Measured> Measured { get; }

    public Reading<TResult> Map<TResult>(Func<T, TResult> map) => new(Measured, found => _value(found).Map(map));

    [Description("The value, from what a renderer found for each measurement")]
    public Fin<T> From(Func<Picture.Measured, Option<object>> found) => _value(found);
}

public sealed class Reading : Applicative<Reading> {
    public static K<Reading, TValue> Pure<TValue>(TValue value) => new Reading<TValue>([], _ => value);

    public static K<Reading, TResult> Map<TSource, TResult>(Func<TSource, TResult> f, K<Reading, TSource> ma) => ma.As().Map(f);

    public static K<Reading, TResult> Apply<TSource, TResult>(K<Reading, Func<TSource, TResult>> mf, K<Reading, TSource> ma) {
        Reading<Func<TSource, TResult>> left = mf.As();
        Reading<TSource> right = ma.As();
        return new Reading<TResult>((left.Measured + right.Measured).Distinct(),
            found => (left.From(found), right.From(found)).Apply(static (map, value) => map(value)).As());
    }

    public static K<Reading, TResult> Apply<TSource, TResult>(K<Reading, Func<TSource, TResult>> mf, Memo<Reading, TSource> ma) => Apply(mf, ma.Value);
}

[SmartEnum]
public sealed partial class LightingKey {
    public static readonly LightingKey HighKey = new(RgbModels.StandardRgb.ToLinear(0.45d), 2f, float.PositiveInfinity);
    public static readonly LightingKey MidKey = new(RgbModels.StandardRgb.ToLinear(0.22d), 3f, 0.42f);
    public static readonly LightingKey LowKey = new(double.NegativeInfinity, float.PositiveInfinity, float.PositiveInfinity);

    private readonly double _minimumMean;
    private readonly float _maximumRatio;
    private readonly float _maximumSplit;

    internal bool Holds(MeasuredLighting lighting) => lighting.MeanLuminance >= _minimumMean && lighting.Ratio <= _maximumRatio && lighting.Split <= _maximumSplit;
}

public sealed record PaletteEntry(Vector3 Color, Vector2 Position, float Share) {
    public static Seq<PaletteEntry> Merge(Seq<PaletteEntry> clusters, Gamut working)
        => toSeq(clusters.OrderByDescending(static cluster => cluster.Share)
            .Select(cluster => {
                Vector3 level = cluster.Color / float.Max(Vector3.Dot(working.Luminance, cluster.Color), FrameStatistic.Floor);
                (double lightness, double red, double yellow) = new Unicolour(working.Configuration, ColourSpace.RgbLinear, level.X, level.Y, level.Z)
                    .ConvertToConfiguration(Configuration.Default).Oklab.Tuple;
                return (Entry: cluster, Perceived: new Vector3((float)lightness, (float)red, (float)yellow));
            })
            .Aggregate(Lst<(PaletteEntry Entry, Vector3 Perceived)>.Empty, static (kept, next) =>
                kept.Index()
                    .Select(pair => (Distance: Vector3.DistanceSquared(pair.Item.Perceived, next.Perceived), pair.Index))
                    .Where(static candidate => candidate.Distance < 0.08f * 0.08f)
                    .DefaultIfEmpty((float.PositiveInfinity, -1))
                    .Min() switch {
                        (_, -1) => kept.Add(next),
                        (_, var index) => kept.SetItem(index, kept[index] with { Entry = kept[index].Entry with { Share = kept[index].Entry.Share + next.Entry.Share } }),
                    })
            .Select(static held => held.Entry)
            .OrderByDescending(static entry => entry.Share));
}

public sealed record MeasuredLighting(
    Vector3 KeyColor, Vector3 FillColor, Vector3 AmbientColor, float Ratio, float Range, float MeteredExposure, float MeanLuminance,
    Vector2 Direction, float Hardness, float Split, bool Backlit, Seq<PaletteEntry> Clusters) {
    public LightingKey Key => toSeq(LightingKey.Items).Find(key => key.Holds(this)).IfNone(LightingKey.LowKey);

    [Description("Colored lights among the two widest clusters, the one on the key's side first")]
    public Seq<PaletteEntry> Gels
        => toSeq(Clusters.Take(2)
            .Filter(static entry => new Unicolour(ColourSpace.Rgb, entry.Color.X, entry.Color.Y, entry.Color.Z).Hsb.S >= 0.18d)
            .OrderByDescending(entry => Vector2.Dot(entry.Position * new Vector2(1f, -1f), Direction)));
}

public sealed record FlowSettings {
    public static FlowSettings Default { get; } = new();

    [Description("Lightness step per pixel below which a patch takes the motion around it")]
    [Range(0f, 1f, MinimumIsExclusive = true)] public float Contrast { get; init; } = 0.004f;

    [Description("Lightness error at which a pixel loses half its say")]
    [Range(0f, 1f, MinimumIsExclusive = true)] public float Outlier { get; init; } = 0.12f;

    [Description("Refinements of each vector")]
    [Range(1, 32)] public int Steps { get; init; } = 3;

    [Description("Pixels both directions may disagree by and still be trusted")]
    [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public float Tolerance { get; init; } = 0.5f;

    [Description("Share of its length a vector may disagree by on top")]
    [Range(0f, 1f)] public float Relative { get; init; } = 0.02f;

    [Description("Share of the textured picture that has to agree for both to be one shot, 0 to find no cut")]
    [Range(0f, 1f)] public float Cut { get; init; } = 0.25f;

    [Description("Farthest motion between the pictures")]
    public ShortSideLength Reach { get; init; } = ShortSideLength.Create(0.12f);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Readings {
    extension<T>(K<Reading, T> reading) {
        public Reading<T> As() => (Reading<T>)reading;
    }
}
