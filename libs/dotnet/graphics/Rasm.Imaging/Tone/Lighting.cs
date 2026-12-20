using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Tone;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class Metering {
    public const float MiddleGray = 0.18f;

    public float Low { get; }
    public float High { get; }
    public float Center { get; }
    public Vector2 Start { get; }
    public Vector2 End { get; }

    [MethodShape]
    public static Fin<Metering> Validated(float low, float high, float center, Vector2 start, Vector2 end)
        => Fault.Unless(
                low is >= 0f and <= 1f && high >= low && high <= 1f && center is >= 0f and <= 1f
                && Vector2.AllWhereAllBitsSet(Vector2.GreaterThanOrEqual(start, Vector2.Zero) & Vector2.LessThanOrEqual(start, end) & Vector2.LessThanOrEqual(end, Vector2.One)),
                ImagingReason.Range, (low, high, center, start, end))
            .Map(_ => new Metering(low, high, center, start, end));

    public Rectangle Window(PixelExtent extent) {
        Vector2 start = Vector2.Round(extent.Point(Start), MidpointRounding.ToEven);
        Vector2 end = Vector2.Round(extent.Point(End), MidpointRounding.ToEven);
        return Rectangle.FromLTRB(int.Min((int)start.X, extent.Width), int.Min((int)start.Y, extent.Height),
            int.Min((int)end.X, extent.Width), int.Min((int)end.Y, extent.Height));
    }
}

[SmartEnum]
public sealed partial class LightingKey {
    public static readonly LightingKey HighKey = new(RgbModels.StandardRgb.ToLinear(0.45d), 2f, float.PositiveInfinity);
    public static readonly LightingKey MidKey = new(RgbModels.StandardRgb.ToLinear(0.22d), 3f, 0.42f);
    public static readonly LightingKey LowKey = new(double.NegativeInfinity, float.PositiveInfinity, float.PositiveInfinity);

    private readonly double _minimumMean;
    private readonly float _maximumRatio;
    private readonly float _maximumSplit;

    internal bool Holds(MeasuredValue.Lighting measured) => measured.MeanLuminance >= _minimumMean && measured.Ratio <= _maximumRatio && measured.Split <= _maximumSplit;
}

public sealed record Highlight(Vector2 Center, float Sharpness, float Intensity, Vector3 Color);

public sealed record ReferenceLighting {
    public float Level { get; init; } = 0.08f;
    public Vector2 Gradient { get; init; }
    public Vector3 Tint { get; init; } = Vector3.One;
    public Seq<Highlight> Highlights { get; init; }
    public float Rim { get; init; }
    public float Vignette { get; init; }
    public float Blinds { get; init; }
    public int Dapples { get; init; }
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

public sealed record LightingReading {
    public LightingReading(MeasuredValue.Lighting measured)
        => (Key, Gels) = (
            toSeq(LightingKey.Items).Find(key => key.Holds(measured)).IfNone(LightingKey.LowKey),
            toSeq(measured.Clusters.Take(2)
                .Filter(static entry => new Unicolour(ColourSpace.Rgb, entry.Color.X, entry.Color.Y, entry.Color.Z).Hsb.S >= 0.18d)
                .OrderByDescending(entry => Vector2.Dot(entry.Position * new Vector2(1f, -1f), measured.Direction))));

    public LightingKey Key { get; }
    public Seq<PaletteEntry> Gels { get; }
}
