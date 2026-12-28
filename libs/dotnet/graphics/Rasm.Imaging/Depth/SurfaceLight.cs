using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SurfaceLight(
    Picture Light,
    Camera Camera,
    Picture Depths) {
    public Option<DepthRange> Coding { get; init; }

    public Option<Picture> Identities { get; init; }

    [Range(0f, float.MaxValue)][Usual(0.1d, 10d)] public float Gain { get; init; } = 1f;

    [Range(0f, 1f)][Usual(0.001d, 0.02d)] public float Tolerance { get; init; } = 0.005f;

    [Range(0f, 1f)] public float Surroundings { get; init; } = 1f;
}
