using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A lit picture of the same scene laid over the surfaces it shows, from wherever its camera stood, so that a view turns at once while light is still being traced")]
public sealed record SurfaceLight(
    [property: Description("Linear light of any size, its coverage in alpha")] Picture Light,
    [property: Description("Camera it was drawn from, with any lens. It may stand where that of the view stood some frames ago")] Camera Camera,
    [property: Description("Distance along that view to what each of its pixels shows, in meters unless a coding is stated")] Picture Depths) {
    [Description("How the depths are stored")]
    public Option<DepthRange> Coding { get; init; }

    [Description("What each of its pixels shows, as the identities of a view hold it. Without them distance alone tells surfaces apart")]
    public Option<Picture> Identities { get; init; }

    [Range(0f, float.MaxValue)] [Usual(0.1d, 10d)] public float Gain { get; init; } = 1f;

    [Description("Height above a surface at which a lit place still belongs to it, as a share of its distance from the eye")]
    [Range(0f, 1f)] [Usual(0.001d, 0.02d)] public float Tolerance { get; init; } = 0.005f;

    [Description("Share of what the lit picture shows beside its surfaces that is shown beside these")]
    [Range(0f, 1f)] public float Surroundings { get; init; } = 1f;
}
