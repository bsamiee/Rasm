
namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SurfaceBoard(
    Picture Picture,
    ScenePlane Plane, UnitsNet.Length Width, UnitsNet.Length Height) {
    public float Opacity { get; init; } = 1f;

    public float Hidden { get; init; }

    public float Back { get; init; } = 1f;

    public float Bias { get; init; } = 0.002f;

    public Option<Picture> Nearest { get; init; }
}
