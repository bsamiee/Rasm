using Rasm.Geometry.Curves;

namespace Arches.Modeling.Profiles;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ArchProfile(ProfileLine Line) {
    internal const double Tolerance = 1e-9;

    public ProfileLine Bedding { get; init; } = Line;

    public Option<PlanarCircle> Wheel { get; init; }

    public static ArchProfile Of(Seq<ArcTurn> line) => new(Chained(line));

    public static ArchProfile Of(Seq<ArcTurn> line, Seq<ArcTurn> bedding, Option<PlanarCircle> wheel = default) => new(Chained(line)) { Bedding = Chained(bedding), Wheel = wheel };

    public Seq<CircularArc> Arcs => Bedding.Arcs;

    public double Rise => Line.At(1d).Imaginary;

    public bool Foiled => !ReferenceEquals(Line, Bedding);

    public bool Pointed => double.Abs(Bedding.Outward(1d).Real) > Tolerance;

    public double Thickest => ThickestFrom(0d);

    public double ThickestFrom(double station)
        => Bedding is ProfileLine.Struck struck
            ? 0.98 * struck.Half.Arcs.Zip(struck.Half.Stations)
                .Filter(pair => pair.First.Sweep > 0d && pair.Second * struck.Half.Length > station * struck.Length)
                .Map(static pair => pair.First.Radius).Min(double.PositiveInfinity)
            : double.PositiveInfinity;

    private static ProfileLine.Struck Chained(Seq<ArcTurn> turns) => new(ArcChain.About(Strokes.Foot, turns, Tolerance).ThrowIfFail());
}
