using System.ComponentModel;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Picture sent through a camera, wires, tapes and a set, shown on a display and looked at. A path with no lines hands the picture to the display as it is, and a display with no height leaves the light of "
    + "the set")]
public sealed record PlayedVideo(Picture Picture, Video_path Path = default, imaging_display Display = default, Display_view View = default) : ProceduralField {
    [Description("Time since the clip began and the display was switched on")]
    public NodaTime.Duration Time { get; init; }

    [Description("Time since the frame before, which phosphor, slow cells and links that feed on the display go on from. None starts each picture anew")]
    public Option<NodaTime.Duration> Interval { get; init; }

    [Description("Years this frame stands on the face, which wears it")]
    public float Wear { get; init; }

    [Description("Picture a field later, for interlaced scan")]
    public Option<Picture> Later { get; init; }

    [Description("Pictures that drive links, at most four, each by the number a link names")]
    public Seq<Picture> Drives { get; init; }

    [Description("Wall a projector shines on, seen as the view sees it")]
    public Option<Picture> Wall { get; init; }

    [Description("One tile of the mask, the share of each color it passes, in place of the openings of the display")]
    public Option<Picture> Tile { get; init; }
}
