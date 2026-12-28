using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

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
