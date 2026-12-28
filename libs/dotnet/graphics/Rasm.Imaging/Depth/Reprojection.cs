using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Reprojection : ProceduralField {
    public sealed record Relight(
        Picture Picture, Picture Depth, Option<Picture> Normal, Option<Picture> Albedo, Camera Camera,
        Seq<RelightLamp> Lamps, float Discontinuity, float ShadowBias, float Roughness, float PriorIllumination) : Reprojection;

    [Description("Blur along the motion of each point to its place an interval of the shutter ago, as Velocity and Flow measure it")]
    public sealed record Blur(
        Picture Picture, Picture Motion, ShutterCurve Shutter,
        [property: Description("Time between the two moments a motion vector joins")] NodaTime.Duration Interval,
        [property: Description("Farthest a point moves from its pictured place, at most 32 tiles")] ShortSideLength Radius,
        int Taps, int Tile) : Reprojection {
        [Description("Meters to the surface of each pixel, which sorts what hides what")]
        public Option<Picture> Depth { get; init; }

        [Description("Meters between surfaces that hide one another")]
        public float Discontinuity { get; init; } = 1f;

        [Description("Seconds from the first column and row to the last, as a rolling shutter reads them")]
        public Vector2 Readout { get; init; }
    }

    [Description("Pixels from each point to its place under the previous camera, trust from 0 to 1, and the change of distance in meters")]
    public sealed record Velocity(Picture Depth, Camera Current, Camera Previous) : Reprojection;

    [Description("Pixels from each point of the picture to its place in the target, with trust from 0 to 1 in the third channel, below 0 all over past a cut")]
    public sealed record Flow(Picture Picture, Picture Target, FlowSettings Settings) : Reprojection;

    [Description("Picture between two others, its moment the share of the way to the second")]
    public sealed record Between(Picture Picture, Picture Next, FlowSettings Settings, float Moment) : Reprojection {
        [Description("Seconds from the first picture to the second")]
        public float Interval { get; init; } = 1f;

        [Description("Motion of the first picture, as a renderer, a fluid or a drawn stroke gives it, its moment counted from that picture. Held alone it moves both, and without either the settings find it")]
        public Option<(Picture Vectors, motion_field Field)> Forward { get; init; }

        [Description("Motion of the second picture, its moment counted from that picture")]
        public Option<(Picture Vectors, motion_field Field)> Backward { get; init; }
    }
}
