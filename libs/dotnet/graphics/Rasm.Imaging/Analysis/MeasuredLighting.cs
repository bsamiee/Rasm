using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Wacton.Unicolour;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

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
