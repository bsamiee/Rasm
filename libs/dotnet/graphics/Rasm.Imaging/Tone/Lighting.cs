using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Tone;

// --- [MODELS] --------------------------------------------------------------------------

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
                Enumerable.Index(kept)
                    .Select(pair => (Distance: Vector3.DistanceSquared(pair.Item.Perceived, next.Perceived), pair.Index))
                    .Where(static candidate => candidate.Distance < 0.08f * 0.08f)
                    .DefaultIfEmpty((float.PositiveInfinity, -1))
                    .Min() switch {
                        (_, -1) => kept.Add(next),
                        (_, var index) => kept[index] switch {
                            var held => kept.SetItem(index, held with { Entry = held.Entry with { Share = held.Entry.Share + next.Entry.Share } }),
                        },
                    })
            .Select(static held => held.Entry)
            .OrderByDescending(static entry => entry.Share));
}

public sealed record LightingReading {
    public LightingReading(MeasuredValue.Lighting measured)
        => (Key, Gels) = (
            LightingKey.Items.First(key => key.Holds(measured)),
            toSeq(measured.Clusters.Take(2)
                .Filter(static entry => new Unicolour(ColourSpace.Rgb, entry.Color.X, entry.Color.Y, entry.Color.Z).Hsb.S >= 0.18d)
                .OrderByDescending(entry => Vector2.Dot(entry.Position * new Vector2(1f, -1f), measured.Direction))));

    public LightingKey Key { get; }
    public Seq<PaletteEntry> Gels { get; }
}
