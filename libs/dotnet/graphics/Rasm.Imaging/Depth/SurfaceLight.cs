using Rasm.Imaging.Cameras;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SurfaceLight(
    Picture Light,
    Camera Camera,
    Picture Depths) {
    public Option<DepthRange> Coding { get; init; }

    public Option<Picture> Identities { get; init; }

    public float Gain { get; init; } = 1f;

    public float Tolerance { get; init; } = 0.005f;

    public float Surroundings { get; init; } = 1f;
}
