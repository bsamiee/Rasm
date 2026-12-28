using System.ComponentModel;
using System.Numerics;
using Rasm.Geometry.Curves;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ArchProfile(
    ProfileLine Line,
    [property: Description("The plain arch around a foiled line, which its beds follow")] Option<ProfileLine> Enclosing = default,
    Option<PlanarCircle> FoilCenters = default) {
    public const double Tolerance = 1e-9;

    public static Complex Foot { get; } = new(-0.5, 0d);

    internal static ArchProfile Of(Seq<ArcTurn> line, Option<Seq<ArcTurn>> enclosing = default, Option<PlanarCircle> foilCenters = default)
        => new(Chained(line), enclosing.Map<ProfileLine>(Chained), foilCenters);

    public ProfileLine Bedding => Enclosing.IfNone(Line);

    public Seq<CircularArc> Arcs => Bedding.Arcs;

    public double Rise => Line.At(1d).Imaginary;

    public bool Foiled => Enclosing.IsSome;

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
