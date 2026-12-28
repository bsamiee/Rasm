using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SurfaceBoard(
    Picture Picture,
    ScenePlane Plane, UnitsNet.Length Width, UnitsNet.Length Height) {
    [Range(0f, 1f)] public float Opacity { get; init; } = 1f;

    [Range(0f, 1f)] public float Hidden { get; init; }

    [Range(0f, 1f)] public float Back { get; init; } = 1f;

    [Range(0f, 1f)][Usual(0d, 0.01d)] public float Bias { get; init; } = 0.002f;

    public Option<Picture> Nearest { get; init; }
}
