using System.Numerics;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Relief;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ReliefGrid(UnitsNet.Length Width, UnitsNet.Length Height) {
    public ReliefGrid(UnitsNet.Length side) : this(side, side) { }

    public WrapMode Across { get; init; } = WrapMode.Clamp;
    public WrapMode Down { get; init; } = WrapMode.Clamp;
}

public closed record ReliefSource {
    public sealed record Heights(int Channel = 0) : ReliefSource;

    public sealed record Normals(int Cycles = 2) : ReliefSource;
}

public sealed record ReliefMesh(
    Picture Positions,
    Picture Charts) {
    public Option<(Picture Normals, Picture Tangents)> Axes { get; init; }

    public Option<KernelRows> Continuations { get; init; }
}

public closed record ReliefMeasure {
    public sealed record Heights : ReliefMeasure;

    public sealed record Normals : ReliefMeasure {
        public int Halvings { get; init; }
    }

    public sealed record EdgeDistance(float Level = 0.5f) : ReliefMeasure;

    public sealed record Variance(int Halvings) : ReliefMeasure;

    public sealed record Sky(UnitsNet.Length Radius) : ReliefMeasure {
        public Option<int> Directions { get; init; }
        public Option<int> Steps { get; init; }

        public imaging_relief_sky_view Parameters() => new() { radius = (float)Radius.Meters, slices = (uint)Directions.IfNone(0), steps = (uint)Steps.IfNone(0) };
    }

    public sealed record Curvature(UnitsNet.Length Radius) : ReliefMeasure;

    public sealed record Downhill(UnitsNet.Length Radius) : ReliefMeasure {
        public float Steepness { get; init; }
        public Vector2 Surface { get; init; }

        public imaging_relief_downslope Parameters() => new() { drift = Surface, radius = (float)Radius.Meters, steepness = Steepness };
    }

    public sealed record Carried(
        Picture Load, Downhill Way, UnitsNet.Length Distance) : ReliefMeasure {
        public Option<Picture> Flow { get; init; }
        public UnitsNet.Angle Turn { get; init; }
        public Option<Picture> Paths { get; init; }
        public Option<UnitsNet.Length> Decay { get; init; }
        public int Steps { get; init; } = 16;
        public Option<(Picture Rank, int Channel, bool Highest)> Extreme { get; init; }
    }

    public int Halved => this switch {
        Normals normals => normals.Halvings,
        Variance variance => variance.Halvings,
        Heights or EdgeDistance or Sky or Curvature or Downhill or Carried => 0,
    };
}

public sealed record ReliefMap(ReliefGrid Grid, ReliefMeasure Measure) : ImageFilter {
    public ReliefSource Source { get; init; } = new ReliefSource.Heights();
    public Option<ReliefMesh> Mesh { get; init; }
}

public sealed record ReliefPadding(ReliefMesh Mesh, int Reach = 16) : ImageFilter {
    public Option<PlaneRole> Role { get; init; }
    public Option<(Picture Painted, Picture Positions, Vector2 Corner)> Tile { get; init; }
}
