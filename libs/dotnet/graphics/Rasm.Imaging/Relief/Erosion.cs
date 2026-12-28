using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Relief;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Storms over a picture of heights, which wear it, carry what they wore and lay it down. A material takes the same process as MaterialSurroundings.Erosion")]
public sealed record Erosion(ReliefGrid Grid, [property: Description("The storms, and how the ground gives way to them")] Relief_erosion Process) {
    [Description("Channel of the picture that holds the heights, not a number where there is none")] public int Channel { get; init; }
    [Description("Mesh the heights lie on. Water then goes on across its charts")] public Option<ReliefMesh> Mesh { get; init; }

    // --- [WEATHER]

    [Description("Share of the open sky in alpha, as ReliefMeasure.Sky gives it, which lets dust fall. All of it when empty")] public Option<Picture> Sky { get; init; }
    [Description("Factor on the rain in red and on what falls in green")] public Option<Picture> Supply { get; init; }
    [Description("Unit gravity to the right and down, the outward normal against up in blue, and in alpha the share of the rain that splashes up from below. An upright wall when empty")]
    public Option<Picture> Facing { get; init; }

    // --- [GROUND]

    [Description("Hardness of the bed over 10 on the scale of Mohs, in red. That of loose earth when empty")] public Option<Picture> Hardness { get; init; }
    [Description("Share of the bed that is open to water in red, all of it when empty")] public Option<Picture> Pores { get; init; }
    [Description("Fill of those pores before the first storm in red")] public Option<Picture> Damp { get; init; }
    [Description("Color of the bed when dry, which what wears off keeps")] public Option<Picture> Color { get; init; }
    [Description("Meters of loose matter that lie on the bed in red, and its color when dry")] public Option<(Picture Depth, Option<Picture> Color)> Loose { get; init; }
    [Description("How far the ground is a source of each of two substances that water dissolves, in red and green")] public Option<Picture> Sources { get; init; }
}

[Description("What storms leave. One simulation makes every picture that is read, and the picture of the ground is kept for the next drawing")]
public sealed record ErodedRelief(
    [property: Description("Height of the bed, then the depths of loose matter, of water left and of the first substance where water dried, in meters")] Picture Ground,
    [property: Description("Water that passes in one storm to the right and down, in cubic meters for each meter of width, and in blue what lets go of an overhang there and falls")] Picture Runoff) {
    [Description("Color of the loose matter when dry, and the fill of the pores in alpha. None where the erosion states no color")] public Option<Picture> Soil { get; init; }
    [Description("Meters of each of the two substances where water dried or soaked in. None where the erosion states no source")] public Option<Picture> Crust { get; init; }

    [Description("The worn heights, the bed with what lies loose on it")]
    public Picture Heights => new Picture.Point(Ground, new ColorTransform.Affine(new Matrix4x4(1f, 1f, 1f, 0f, 1f, 1f, 1f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 1f)));
}
