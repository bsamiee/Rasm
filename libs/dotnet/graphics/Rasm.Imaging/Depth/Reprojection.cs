using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Motion of a part of a frame, as a clip, a fluid or a drawn stroke gives it, and how its vectors read")]
public sealed record MotionLayer(Picture Vectors, motion_field Field) {
    [Description("Place of its picture on the frame. Nothing outside moves")]
    public UnitRect Place { get; init; } = UnitRect.Unit;

    [Description("Share of its motion taken, below 0 to run against it")]
    public float Share { get; init; } = 1f;

    [Description("Whether it moves on top of the motion below, as smoke drifts through a picture that pans. Else it takes its place as far as it is trusted")]
    public bool Added { get; init; }
}

public closed record Reprojection : ProceduralField {
    [Description("Exposure of a picture over the motion of each point and the turn of the camera")]
    public sealed record Blur(
        Picture Picture, Shutter Shutter,
        [property: Description("Time from the picture to the one its motion and turn lead to, below 0 for an earlier one")] NodaTime.Duration Interval,
        [property: Description("Farthest a point is followed from its pictured place")] ShortSideLength Radius, int Taps) : Reprojection {
        [Description("Pixels each point moves in that time, with trust from 0 to 1, as Velocity and Flow measure them. The turn stays out of them")]
        public Option<Picture> Motion { get; init; }

        [Description("Turn of the camera in that time, which takes its directions then to those of the picture")]
        public Option<(LensProjection.Rectilinear Lens, Quaternion Turn)> Turned { get; init; }

        [Description("Meters to the surface of each pixel, which sorts what hides what")]
        public Option<Picture> Depth { get; init; }

        [Description("Picture this made of what the scene hides, which fills the places moving things leave")]
        public Option<Picture> Behind { get; init; }

        [Description("Meters between surfaces that hide one another")]
        public float Discontinuity { get; init; } = 1f;

        [Description("Noise between the moments, another draw of it for another frame")]
        public HashSeed Seed { get; init; }

        [Description("Size of the whole picture and the first pixel of this part in it. The turning lens is that of the whole")]
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }

    [Description("Pixels from each point to its place under the previous camera, trust from 0 to 1, and the change of distance in meters")]
    public sealed record Velocity(Picture Depth, Camera Current, Camera Previous) : Reprojection;

    [Description("Pixels from each point of the picture to its place in the target, with trust from 0 to 1 in the third channel, below 0 all over past a cut")]
    public sealed record Flow(Picture Picture, Picture Target, FlowSettings Settings) : Reprojection;

    [Description("One motion of a whole frame made of several, the lowest first, in pixels with trust from 0 to 1 over the seconds stated, below 0 to lead back")]
    public sealed record Joined(Seq<MotionLayer> Layers, float Seconds) : Reprojection;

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
