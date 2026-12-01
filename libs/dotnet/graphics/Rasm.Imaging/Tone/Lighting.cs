using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Tone;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class LightingKey {
    public static readonly LightingKey HighKey = new(Linear(0.45f), 2f, float.PositiveInfinity);
    public static readonly LightingKey MidKey = new(Linear(0.22f), 3f, 0.42f);
    public static readonly LightingKey LowKey = new(0f, float.PositiveInfinity, float.PositiveInfinity);

    private readonly float minimumMean;
    private readonly float maximumRatio;
    private readonly float maximumSplit;

    public bool Holds(LightingReading reading) => reading.Measured.MeanLuminance >= minimumMean && reading.Measured.Ratio <= maximumRatio && reading.Measured.Split <= maximumSplit;

    private static float Linear(float encoded) => (float)new Unicolour(ColourSpace.Rgb, encoded, encoded, encoded).RgbLinear.R;
}

public sealed record PaletteEntry(Vector3 Color, Vector2 Position, float Share) {
    private const double MergeDistance = 0.08d;

    public float Chroma => float.Max(Color.X, float.Max(Color.Y, Color.Z)) switch {
        > 0f and var peak => (peak - float.Min(Color.X, float.Min(Color.Y, Color.Z))) / peak,
        _ => 0f,
    };

    public static Seq<PaletteEntry> Merged(Seq<PaletteEntry> clusters, Gamut gamut) =>
        toSeq(clusters.OrderByDescending(static cluster => cluster.Share)).Fold(Seq<(PaletteEntry Entry, Unicolour Perceived)>(), (kept, entry) => {
            Vector3 level = entry.Color / float.Max(Vector3.Dot(gamut.Luminance, entry.Color), FrameStatistic.Floor);
            Unicolour perceived = new Unicolour(gamut.Configuration, ColourSpace.RgbLinear, level.X, level.Y, level.Z).ConvertToConfiguration(Configuration.Default);
            return kept.Map((held, index) => (Distance: held.Perceived.Difference(perceived, DeltaE.Ok), Index: index))
                .Filter(static near => near.Distance < MergeDistance).AsIterableNE().Map(static near => Enumerable.Min(near))
                .Match(
                    Some: nearest => kept.Map((held, index) => index == nearest.Index ? (held.Entry with { Share = held.Entry.Share + entry.Share }, held.Perceived) : held),
                    None: () => kept.Add((entry, perceived)));
        }).Map(static held => held.Entry);
}

public sealed record LightingReading(Gamut Gamut, MeasuredValue.Lighting Measured) {
    public LightingKey Key => LightingKey.Items.First(key => key.Holds(this));

    public Option<Wacton.Unicolour.Temperature> KeyWhite => Gamut.Temperature(Measured.KeyColor).ToOption();

    public Seq<PaletteEntry> Palette => PaletteEntry.Merged(Measured.Clusters, Gamut);

    public Option<(PaletteEntry Key, PaletteEntry Accent)> Gels =>
        Palette.Take(2).Filter(static entry => entry.Chroma >= 0.18f) switch {
            [var first, var second] => Some(Vector2.Dot(new Vector2(first.Position.X - second.Position.X, second.Position.Y - first.Position.Y), Measured.Direction) >= 0f ? (first, second) : (second, first)),
            _ => None,
        };
}
