using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A picture on a board that stands among the surfaces of a view, behind what lies before it, as a poster, a sign or a screen")]
public sealed record SurfaceBoard(
    [property: Description("Linear picture of any size, its first row at the top")] Picture Picture,
    [property: Description("Plane it stands on, from its lower left corner")] ScenePlane Plane, UnitsNet.Length Width, UnitsNet.Length Height) {
    [Description("Share of its cover the picture keeps")]
    [Range(0f, 1f)] public float Opacity { get; init; } = 1f;

    [Description("Share of that it keeps behind a surface")]
    [Range(0f, 1f)] public float Hidden { get; init; }

    [Description("Share of that it keeps seen from behind, where it shows its mirror image")]
    [Range(0f, 1f)] public float Back { get; init; } = 1f;

    [Description("Share of its distance it may lie behind a surface and still stand before it, so one hung on a wall shows")]
    [Range(0f, 1f)] [Usual(0d, 0.01d)] public float Bias { get; init; } = 0.002f;

    [Description("Meters along the view to what is drawn at each pixel, where more than the surfaces is, as sprites")]
    public Option<Picture> Nearest { get; init; }
}
