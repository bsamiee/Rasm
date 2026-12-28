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
        Seq<RelightLamp> Lamps, float Discontinuity, float ShadowBias, float Roughness, float PriorIllumination) : Reprojection {
        [Description("Share of the old light that stays with its shadows. 1 adds the lamps to the scene, 0 evens the old light out first")]
        public float Retained { get; init; } = 1f;

        [Description("Share of the full light left everywhere once the old light is evened out")]
        public float Ambient { get; init; } = 1f;

        [Description("Light already on the scene as a share of the full light, a picture of it or how it is estimated")]
        public Option<PresentLight> Present { get; init; }
    }

    [Description("Exposure of a picture over the motion of each point and the turn of the camera")]
    public sealed record Blur(
        Picture Picture, Shutter Shutter,
        [property: Description("Time from the picture to the one its motion and turn lead to, below 0 for an earlier one")] NodaTime.Duration Interval,
        [property: Description("Farthest a point is followed from its pictured place")] ShortSideLength Radius, int Taps) : Reprojection {
        [Description("Pixels each point moves in that time, with trust from 0 to 1, as Velocity and Flow measure them. The turn stays out of them")]
        public Option<Picture> Motion { get; init; }

        [Description("Turn of the camera in that time, which takes its directions then to those of the picture")]
        public Option<(Projection.Rectilinear Lens, Quaternion Turn)> Turned { get; init; }

        [Description("Meters to the surface of each pixel, which sorts what hides what")]
        public Option<Picture> Depth { get; init; }

        [Description("Picture this made of what the scene hides, which fills the places moving things leave")]
        public Option<Picture> Behind { get; init; }

        [Description("Meters between surfaces that hide one another")]
        public float Discontinuity { get; init; } = 1f;

        [Description("Noise between the moments, another draw of it for another frame")]
        public HashSeed Seed { get; init; }
    }

    [Description("Pixels from each point to its place under the previous camera, trust from 0 to 1, and the change of distance in meters")]
    public sealed record Velocity(Picture Depth, Camera Current, Camera Previous) : Reprojection;

    [Description("Pixels from each point of the picture to its place in the target, with trust from 0 to 1 in the third channel, below 0 all over past a cut")]
    public sealed record Flow(Picture Picture, Picture Target, FlowSettings Settings) : Reprojection;

    [Description("Picture between two others, its moment the share of the way to the second")]
    public sealed record Between(Picture Picture, Picture Next, FlowSettings Settings, float Moment) : Reprojection {
        [Description("Seconds from the first picture to the second")]
        public float Interval { get; init; } = 1f;

        [Description("Halvings of the pictures at which their motion is found. 1 takes a quarter of the time and memory, and motion follows edges to two pixels")]
        public int Halvings { get; init; }

        [Description("Motion of the first picture, as a renderer, a fluid or a drawn stroke gives it, its moment counted from that picture. Held alone it moves both, and without either the settings find it")]
        public Option<(Picture Vectors, motion_field Field)> Forward { get; init; }

        [Description("Motion of the second picture, its moment counted from that picture")]
        public Option<(Picture Vectors, motion_field Field)> Backward { get; init; }
    }
}
