using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Relief;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Size of one texel of a relief on its surface, and what lies past the edges")]
public sealed record ReliefGrid(UnitsNet.Length Width, UnitsNet.Length Height) {
    public ReliefGrid(UnitsNet.Length side) : this(side, side) { }

    [Description("What lies past the left and right edges")] public WrapMode Across { get; init; } = WrapMode.Clamp;
    [Description("What lies past the top and bottom edges")] public WrapMode Down { get; init; } = WrapMode.Clamp;
}

[Description("What the picture a relief is measured from holds")]
public closed record ReliefSource {
    [Description("Heights in meters in one channel, not a number where there is none")]
    public sealed record Heights([property: Range(0, 3)] int Channel = 0) : ReliefSource;

    [Description("Unit normals, y up, with 1 in alpha where there is a surface. The heights are found from them")]
    public sealed record Normals : ReliefSource {
        [Description("Passes that settle the heights")][Range(0, 256)] public int Passes { get; init; } = 8;
        [Description("Share of the disagreement each pass removes")][Range(0f, 1f)] public float Relaxation { get; init; } = 0.8f;
    }
}

[Description("Mesh a relief lies on, baked to pictures of its size. Normals then stand in the frame of the mesh")]
public sealed record ReliefMesh(
    [property: Description("Point in meters under each texel, and its coverage in alpha")] Picture Positions,
    [property: Description("Texture of 32-bit counts with the number of the chart each texel lies in. Texels of two charts are no neighbors")] Picture Charts,
    [property: Description("Unit normal")] Picture Normals,
    [property: Description("Unit tangent, and in alpha the sign of its bitangent, 0 where it has none")] Picture Tangents);

public closed record ReliefMeasure {
    [Description("Heights in meters, for a relief that holds normals")]
    public sealed record Heights : ReliefMeasure;

    [Description("Unit normals, y up, with 1 in alpha where there is a height")]
    public sealed record Normals : ReliefMeasure {
        [Description("Halvings of the picture. A texel then holds the mean slope of those under it, and in alpha the share of them that has a height")]
        [Range(0, 15)]
        public int Halvings { get; init; }
    }

    [Description("Variance of the slopes that a picture halved so many times hides: across in red, between the axes in green and down in blue. The roughness of a far view takes it in")]
    public sealed record Variance([property: Range(0, 15)] int Halvings) : ReliefMeasure;

    [Description("Mean direction of the open sky, y up, and in alpha the share of its light a point receives")]
    public sealed record Sky([property: Description("Distance within which relief shades a point")] UnitsNet.Length Radius) : ReliefMeasure {
        [Description("Directions the horizon is traced along. Omit for the usual count")][Range(1, 64)] public Option<int> Directions { get; init; }
        [Description("Samples along each direction. Omit for the usual count")][Range(1, 256)] public Option<int> Steps { get; init; }
    }

    [Description("Largest and smallest convexity in 1/m in red and green, then the axis of the largest to the right and down")]
    public sealed record Curvature([property: Description("Radius of the disc the surface is averaged over")] UnitsNet.Length Radius) : ReliefMeasure;

    [Description("Way downhill to the right and down, its length from 0 on level ground toward 1 on steep ground")]
    public sealed record Downhill([property: Description("Radius of the disc slopes are averaged over")] UnitsNet.Length Radius) : ReliefMeasure {
        [Description("Slope at which the length is one half, 0 for a length of 1 wherever the ground falls")] public float Steepness { get; init; }
        [Description("Slope of the surface the relief lies on, to the right and down. (0, 1) for a wall")] public Vector2 Surface { get; init; }
    }

    [Description("A picture carried along the way downhill, as rain carries dirt")]
    public sealed record Carried(
        Picture Load, Downhill Way, [property: Description("Path covered where the way has length 1, below 0 to carry uphill")] UnitsNet.Length Distance) : ReliefMeasure {
        [Description("Way of the caller's own in place of the one downhill")] public Option<Picture> Flow { get; init; }
        [Description("Turn from the way. A quarter turn follows the contours")] public UnitsNet.Angle Turn { get; init; }
        [Description("Turn of each path in radians in red, and a factor on its length in green")] public Option<Picture> Paths { get; init; }
        [Description("Distance over which the load falls to 1/e. Omit for one that loses nothing")] public Option<UnitsNet.Length> Decay { get; init; }
        [Description("Samples along the path")][Range(1, 256)] public int Steps { get; init; } = 16;
        [Description("Picture and channel whose highest or lowest value on the path says where the load comes from. Omit for the mean of the path")]
        public Option<(Picture Rank, int Channel, bool Highest)> Extreme { get; init; }
    }

    internal int Halved => this switch {
        Normals normals => normals.Halvings,
        Variance variance => variance.Halvings,
        Heights or Sky or Curvature or Downhill or Carried => 0,
    };
}
