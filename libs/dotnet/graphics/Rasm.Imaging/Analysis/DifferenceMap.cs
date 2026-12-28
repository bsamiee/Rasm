using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Distance in Oklab, signed change in lightness and coverage of either picture")]
public sealed record DifferenceMap(Picture First, Picture Second) : PictureGenerator {
    public ColorEncoding Encoding { get; init; } = ColorEncoding.LinearSrgb;
    public Matrix3x2 Alignment { get; init; } = Matrix3x2.Identity;
    [Description("Pixels per degree at the eye. Zero compares unfiltered colors")]
    public float PixelsPerDegree { get; init; }
    public uint Reach { get; init; }
    public Option<Rectangle> Region { get; init; }
    public Option<Picture> Selection { get; init; }
    public Option<Picture> Motion { get; init; }

    [Description("Compare two linear pictures after aligning the second to the first by optical flow")]
    public static DifferenceMap Registered(Picture first, Picture second, PixelExtent extent)
        => new(first, second) { Motion = Some<Picture>(new Picture.Generated(extent, new OpticalFlow(first, second, FlowSettings.Default))) };
}
