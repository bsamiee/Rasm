using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct GaussianSplat(Vector3 Center, float Opacity, Vector3 First, Vector3 Second, Vector3 Third);

public sealed record SplatPicture(Camera Camera, KernelRows Rows, KernelRows Harmonics) : PictureGenerator {
    public Splats Projection { get; init; } = Splats.Whole;
    public Sprites Drawing { get; init; } = Sprites.Default;
    public Option<Picture> Scene { get; init; }
    public Option<Picture> Depth { get; init; }
    public Option<(Vector3 Lower, Vector3 Upper)> Bounds { get; init; }
    public (double X, double Y, double Z) Origin { get; init; }
    public Option<ModelSection> Section { get; init; }

    public static SplatPicture Of(Camera camera, ReadOnlySpan<GaussianSplat> rows, Seq<Vector3> harmonics, int degree)
        => new(camera, KernelRows.Of(rows), KernelRows.Of<(Half Red, Half Green, Half Blue)>([.. harmonics.Map(static light => ((Half)light.X, (Half)light.Y, (Half)light.Z))])) {
            Projection = Splats.Whole with { Degree = degree },
        };

    public Picture Drawn() => new Picture.Generated(Camera.Lens.Extent, this);
}
