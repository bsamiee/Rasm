using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging.Color;
using UnitsNet;
using static Rasm.Imaging.Analysis.AnalysisTypes;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What counts when pictures are ranked by how close they look")]
public sealed record AppearanceSearch {
    private readonly struct Comparing(Appearance_measurement query, Appearance_measurement[] looks, Appearance_comparison settings, Appearance_difference[] found) : IAction {
        public unsafe void Invoke(int i) {
            float* workspace = stackalloc float[appearance_comparison_workspace];
            (Appearance_measurement first, Appearance_measurement second) = (query, looks[i]);
            found[i] = appearance_difference(&first, &second, settings, workspace);
        }
    }

    public static AppearanceSearch Default { get; } = new();

    [Description("Weight of color, 0 to leave it out")]
    [Range(0f, float.MaxValue)] public float Color { get; init; } = 1f;

    [Description("Weight of texture, 0 to leave it out. Colors stated without a picture are compared by color alone")]
    [Range(0f, float.MaxValue)] public float Texture { get; init; } = 2f;

    [Description("Usual difference of exposure between two pictures in stops, 0 to take colors as they stand")]
    [Range(0f, 8f)] public float Stops { get; init; } = 1f;

    [Description("Usual difference of tint between their lamps, 0 for lamps of one color")]
    [Range(0f, 1f)] public float Tint { get; init; } = 0.15f;

    [Description("Share of each picture whose color may go without a match, such as mortar or a window")]
    [Range(0f, 0.9f)] public float Unmatched { get; init; }

    [Description("Whether a pattern that runs another way is a different pattern")]
    public bool Upright { get; init; }

    public AppearanceDifference Difference(Appearance first, Appearance second) => Rank(first, Seq(second), identity)[0].Difference;

    [Description("Every candidate with its difference from the query, nearest first")]
    public Seq<(T Item, AppearanceDifference Difference)> Rank<T>(Appearance query, Seq<T> candidates, Func<T, Appearance> appearance) {
        Appearance_measurement first = query.Measurement;
        Appearance_measurement[] looks = [.. candidates.Map(candidate => appearance(candidate).Measurement)];
        Appearance_difference[] found = new Appearance_difference[looks.Length];
        Appearance_comparison settings = new() { stops = Stops, tint = Tint, unmatched = float.Clamp(Unmatched, 0f, 0.9f), turning = Upright ? 0u : 1u };
        ParallelHelper.For(0, looks.Length, new Comparing(first, looks, settings, found), 16);
        return toSeq(candidates.Map((candidate, index) => (Item: candidate, Difference: Explained(first, looks[index], found[index]))).OrderBy(static row => row.Difference.Distance)).Strict();
    }

    private AppearanceDifference Explained(Appearance_measurement first, Appearance_measurement second, Appearance_difference found) {
        (bool compared, bool sized, bool known) = (found.texture.compared > 0u, first.width > 0f, second.width > 0f);
        float texture = first.octave_count > 0u ? Texture : 0f;
        float distance = (Color * found.color.distance + texture * (compared ? found.texture.distance : 1f)) / (Color + texture);
        float stops = Vector3.Sum(found.color.light) / 3f;
        float[] matches = ((ReadOnlySpan<float>)found.color.matches).ToArray();
        return new AppearanceDifference {
            Distance = float.IsNaN(distance) ? float.PositiveInfinity : distance,
            Color = new ColorDifference {
                Distance = found.color.distance,
                Stops = stops,
                Tint = found.color.light - new Vector3(stops),
                Matches = toSeq(matches.Index().Where(static match => match.Item > 0f).OrderByDescending(static match => match.Item).Select(match =>
                    (First: Stated(first.colors[match.Index / appearance_most_colors]), Second: Stated(second.colors[match.Index % appearance_most_colors]), Share: match.Item))).Strict(),
            },
            Texture = compared
                ? Some(new TextureDifference {
                    Distance = found.texture.distance,
                    Coarseness = sized && known ? Some(float.Exp2(found.texture.octaves)) : None,
                    ImpliedWidth = !sized && known ? Some(UnitsNet.Length.FromMeters((double)float.Exp2(found.texture.octaves))) : None,
                    Turn = Angle.FromRadians((double)found.texture.turn),
                    Contrast = float.Exp2(found.texture.contrast),
                    Chroma = float.Exp2(found.texture.chroma),
                    Edges = found.texture.edges,
                    Direction = found.texture.direction,
                    Regularity = found.texture.regularity,
                })
                : None,
        };

        static PaletteColor Stated(Appearance_color color) => new(color.lab, color.share);
    }
}
