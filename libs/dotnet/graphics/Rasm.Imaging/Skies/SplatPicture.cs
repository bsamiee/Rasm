using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A Gaussian in the scene, with its three axes each one deviation long in meters")]
public readonly record struct GaussianSplat(Vector3 Center, float Opacity, Vector3 First, Vector3 Second, Vector3 Third);

[Description("A scan seen through a lens. Each row holds a GaussianSplat, with the RGB half triples of its harmonics in band order in a separate table")]
public sealed record SplatPicture(Camera Camera, KernelRows Rows, KernelRows Harmonics) : PictureGenerator {
    public Splats Projection { get; init; } = Splats.Whole;
    public Sprites Drawing { get; init; } = Sprites.Default;
    [Description("Picture behind the scan, linear and premultiplied")] public Option<Picture> Scene { get; init; }
    [Description("Meters along the view at which a surface hides the scan")] public Option<Picture> Depth { get; init; }
    [Description("Box in meters around the centers to keep")] public Option<(Vector3 Lower, Vector3 Upper)> Bounds { get; init; }
    [Description("Place in the world the camera and the scan are measured from")] public (double X, double Y, double Z) Origin { get; init; }
    public Option<ModelSection> Section { get; init; }

    [Description("A cloud with one RGB coefficient for each harmonic up to the given degree, for each splat in turn")]
    public static SplatPicture Of(Camera camera, ReadOnlySpan<GaussianSplat> rows, Seq<Vector3> harmonics, int degree)
        => new(camera, KernelRows.Of(rows), KernelRows.Of<(Half Red, Half Green, Half Blue)>([.. harmonics.Map(static light => ((Half)light.X, (Half)light.Y, (Half)light.Z))])) {
            Projection = Splats.Whole with { Degree = degree },
        };

    public Picture Drawn() => new Picture.Generated(Camera.Lens.Extent, this);
}
