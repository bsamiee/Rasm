using System.Numerics;
using Rasm.Geometry.Curves;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ArchProfile(ProfileLine Line) {
    public const double Tolerance = 1e-9;

    public static Complex Foot { get; } = new(-0.5, 0d);

    public ProfileLine Bedding { get; init; } = Line;

    public Option<PlanarCircle> FoilCenters { get; init; }

    internal static ArchProfile Of(Seq<ArcTurn> line) => new(Chained(line));

    internal static ArchProfile Of(Seq<ArcTurn> line, Seq<ArcTurn> bedding, Option<PlanarCircle> foilCenters = default)
        => new(Chained(line)) { Bedding = Chained(bedding), FoilCenters = foilCenters };

    public Seq<CircularArc> Arcs => Bedding.Arcs;

    public double Rise => Line.At(1d).Imaginary;

    public bool Foiled => !ReferenceEquals(Line, Bedding);

    public bool Pointed => double.Abs(Bedding.Outward(1d).Real) > Tolerance;

    public double Thickest => ThickestFrom(0d);

    internal double ThickestFrom(double station)
        => Bedding is ProfileLine.Struck struck
            ? 0.98 * struck.Half.Arcs.Zip(struck.Half.Stations)
                .Filter(pair => pair.First.Sweep > 0d && pair.Second * struck.Half.Length > station * struck.Length)
                .Map(static pair => pair.First.Radius).Min(double.PositiveInfinity)
            : double.PositiveInfinity;

    private static ProfileLine.Struck Chained(Seq<ArcTurn> turns) => new(ArcChain.About(Foot, turns, Tolerance).ThrowIfFail());
}
