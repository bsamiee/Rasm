using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Effect whose settings alone say where each point goes")]
public readonly union WarpShape(RadialWarp, WaveWarp, Turbulence, EdgeCurl, Liquify);

[Description("Way from a point of the result to the picture. Matrices are for row vectors, and moves are in short sides")]
public closed record WarpMap {
    public sealed record Homography([property: Description("Takes a pixel of the result to the picture. Its third column gives frames back")] Matrix4x4 Matrix) : WarpMap {
        public Homography(Matrix3x2 transform) : this(new Matrix4x4(transform)) { }
    }

    [Description("Planes that meet, as the walls of a corner. A pixel goes onto the plane it lies in, or the nearest, from 0 to 1, and from there to the picture")]
    public sealed record Faces(Seq<(Matrix4x4 Onto, Matrix4x4 Taken)> Planes) : WarpMap;

    [Description("Turn between the lens the result is seen through and the one that took the picture")]
    public sealed record Lens(Projection Output, Projection Input, Quaternion Turn) : WarpMap;

    [Description("Reads the place itself, as shares of the picture with coverage in the fourth lane. Other programs count the shares of its height upward")]
    public sealed record Places(Picture Plane, bool Upward = false) : WarpMap;

    [Description("Moves by the lanes of a plane, which the gain takes to the way right, the way down, frames back and coverage")]
    public sealed record Offsets(Picture Plane, Matrix4x4 Gain) : WarpMap;

    [Description("Moves by the rise of the height in the third lane over a short side, and by a share of the first two lanes as they are")]
    public sealed record Slopes(Picture Height, Matrix3x2 Gain, float Carried = 0f) : WarpMap;

    public sealed record Drawn(WarpShape Shape, HashSeed Seed = default, double Time = 0d) : WarpMap;

    [Description("Strength of the move, 1 for the whole and below 0 the other way")]
    public VaryingNumber Share { get; init; } = new(1f);

    [Description("How the picture this map reads ends at its sides and at its top and bottom. None lets the next map go on past them")]
    public Option<(WrapMode Across, WrapMode Down)> Border { get; init; }
}
