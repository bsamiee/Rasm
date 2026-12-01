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

    private readonly double minimumMean;
    private readonly float maximumRatio;
    private readonly float maximumSplit;

    internal bool Holds(MeasuredValue.Lighting measured) => measured.MeanLuminance >= minimumMean && measured.Ratio <= maximumRatio && measured.Split <= maximumSplit;
}

public sealed record PaletteEntry(Vector3 Color, Vector2 Position, float Share) {
    public static Seq<PaletteEntry> Merge(Seq<PaletteEntry> clusters, Gamut working) =>
        toSeq(toSeq(clusters.OrderByDescending(static cluster => cluster.Share))
            .Map(cluster => (cluster.Color / float.Max(Vector3.Dot(working.Luminance, cluster.Color), FrameStatistic.Floor)) switch {
                var level => (Entry: cluster, Perceived: new Unicolour(working.Configuration, ColourSpace.RgbLinear, level.X, level.Y, level.Z).ConvertToConfiguration(Configuration.Default)),
            })
            .Fold(Lst<(PaletteEntry Entry, Unicolour Perceived)>.Empty, static (kept, next) =>
                toSeq(Range(0, kept.Count))
                    .Map(index => (Distance: kept[index].Perceived.Difference(next.Perceived, DeltaE.Ok), Index: index))
                    .Filter(static near => near.Distance < 0.08d)
                    .Min<Seq, (double Distance, int Index)>()
                    .Match(
                        Some: near => kept[near.Index] switch { var held => kept.SetItem(near.Index, held with { Entry = held.Entry with { Share = held.Entry.Share + next.Entry.Share } }) },
                        None: () => kept.Add(next)))
            .Map(static held => held.Entry)
            .OrderByDescending(static entry => entry.Share));
}

public sealed record LightingReading {
    public LightingReading(Gamut working, MeasuredValue.Lighting measured) =>
        (Key, Palette, Gels) = PaletteEntry.Merge(measured.Clusters, working) switch {
            var palette => (
                LightingKey.Items.First(key => key.Holds(measured)),
                palette,
                toSeq(palette.Take(2)
                    .Filter(static entry => new Unicolour(ColourSpace.Rgb, entry.Color.X, entry.Color.Y, entry.Color.Z).Hsb.S >= 0.18d)
                    .OrderByDescending(entry => Vector2.Dot(entry.Position * new Vector2(1f, -1f), measured.Direction)))),
        };

    public LightingKey Key { get; }
    public Seq<PaletteEntry> Palette { get; }
    public Seq<PaletteEntry> Gels { get; }
}
