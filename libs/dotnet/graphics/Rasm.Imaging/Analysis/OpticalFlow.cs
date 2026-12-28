using System.ComponentModel;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Pixels from each point of the picture to its place in the target, with trust from 0 to 1 in the third channel, below 0 all over past a cut")]
public sealed record OpticalFlow(Picture Picture, Picture Target, FlowSettings Settings) : PictureGenerator;

[Description("Pixels from each point to its place under the previous camera, trust from 0 to 1, and the change of distance in meters")]
public sealed record CameraVelocity(Picture Depth, Camera Current, Camera Previous) : PictureGenerator;

[Description("Motion of a part of a frame, as a clip, a fluid or a drawn stroke gives it, and how its vectors read")]
public sealed record MotionLayer(Picture Vectors, shading_motion_field Field) {
    [Description("Place of its picture on the frame. Nothing outside moves")]
    public UnitRect Place { get; init; } = UnitRect.Unit;

    [Description("Share of its motion taken, below 0 to run against it")]
    public float Share { get; init; } = 1f;

    [Description("Whether it moves on top of the motion below, as smoke drifts through a picture that pans. Else it takes its place as far as it is trusted")]
    public bool Added { get; init; }
}

[Description("One motion of a whole frame made of several, the lowest first, in pixels with trust from 0 to 1 over the seconds stated, below 0 to lead back")]
public sealed record JoinedMotion(Seq<MotionLayer> Layers, float Seconds) : PictureGenerator;

[Description("Picture between two others, its moment the share of the way to the second")]
public sealed record PictureBetween(Picture Picture, Picture Next, FlowSettings Settings, float Moment) : PictureGenerator {
    [Description("Seconds from the first picture to the second")]
    public float Interval { get; init; } = 1f;

    [Description("Motion of the first picture, as a renderer, a fluid or a drawn stroke gives it, its moment counted from that picture. Held alone it moves both, and without either the settings find it")]
    public Option<(Picture Vectors, shading_motion_field Field)> Forward { get; init; }

    [Description("Motion of the second picture, its moment counted from that picture")]
    public Option<(Picture Vectors, shading_motion_field Field)> Backward { get; init; }
}
