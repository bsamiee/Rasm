using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What a camera sees at each pixel, which everything drawn on its surfaces reads. Its lens keeps straight lines straight")]
public sealed record ViewSurface(Camera Camera, [property: Description("Point each pixel sees in meters, its coverage in alpha")] Picture Positions) {
    [Description("Unit directions in the world. Without them each flat face gives its own")]
    public Option<Picture> Normals { get; init; }

    [Description("A texture of two whole numbers of 32 bits: the object, then its material with the cut that opened it in the top 4 bits. Neighbors with other numbers belong to another surface")]
    public Option<Picture> Identities { get; init; }
}

[Description("A number read from each pixel of a surface, in red with its coverage in green")]
public closed record SurfaceReading {
    [Description("Radians between the surface and a direction, as the slope of a roof against up")]
    public sealed record Slope(Vector3 Up) : SurfaceReading;

    [Description("Radians the surface turns about up from north, by the right hand. Missing where it lies flat")]
    public sealed record Heading(Vector3 Up, Vector3 North) : SurfaceReading;

    [Description("Radians between the mirrored view and a direction, whose even bands show how smooth a surface runs")]
    public sealed record Mirrored(Vector3 Toward) : SurfaceReading;

    [Description("Meters along up from a point")]
    public sealed record Height(Vector3 Up, Vector3 From) : SurfaceReading;

    [Description("Meters from the eye along the view")]
    public sealed record Distance : SurfaceReading;

    [Description("Meters a surface lies behind the points of a scene. Missing where it is seen")]
    public sealed record Hidden([property: Description("Point each pixel of the scene sees in meters")] Picture Scene, UnitsNet.Length Tolerance) : SurfaceReading;

    [Description("Bend of the strongest direction in one over meters, above 0 where the surface stands out")]
    public sealed record Bend([property: Description("Distance over which it bends, so a wide one passes over fine relief")] UnitsNet.Length Reach) : SurfaceReading;

    [Description("Light from lamps in the units of their radiance, or over what flat ground receives")]
    public sealed record Lit(Seq<EffectLamp> Lamps) : SurfaceReading {
        [Description("Direction the flat ground faces whose light counts as 1")]
        public Option<Vector3> Ground { get; init; }

        [Description("Light that reaches every side alike")]
        public float Ambient { get; init; }

        [Description("Weight a lamp keeps on a slope that runs across it. 1 lights every slope alike")]
        [Range(0f, 1f)] public float Aspect { get; init; } = 1f;
    }
}

[Description("What a tone of a surface follows")]
public enum SurfaceTone {
    [Description("Cosine between the surface and the right of the picture")] Right,
    [Description("Cosine between the surface and the top of the picture")] Up,
    [Description("Cosine between the surface and the light")] Light,
    [Description("Cosine between the surface and the eye")] Facing,
    [Description("Meters from the eye along the view")] Depth,
    [Description("Number of a picture laid beside the surface")] Measure,
}

[Description("Side of a table of colors, with the values at its first and last color, whichever is the larger")]
public sealed record ToneAxis(SurfaceTone Tone, LevelRange Range);

[Description("A flat mirror in the scene, as a floor, a table or still water")]
public sealed record MirrorPlane(Vector3 Origin, Vector3 Normal) {
    [Description("Distance from the plane at which a surface still belongs to it")]
    [Range(0.00001d, double.PositiveInfinity)] public UnitsNet.Length Tolerance { get; init; } = UnitsNet.Length.FromCentimeters(1d);

    [Description("Farthest a surface turns from the plane and still belongs to it")]
    [Range(0d, double.Pi / 2d), Usual(0d, double.Pi / 6d)] public Angle Turned { get; init; } = Angle.FromDegrees(15d);
}
