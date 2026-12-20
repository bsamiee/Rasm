using System.Numerics;
using NetTopologySuite.Geometries;
using NetTopologySuite.Simplify;

namespace Rasm.Geometry.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StationedPolyline {
    private StationedPolyline(Seq<Complex> vertices, Seq<double> stations) => (Vertices, Stations) = (vertices, stations);

    public Seq<Complex> Vertices { get; }

    public Seq<double> Stations { get; }

    public double Length => Stations[^1];

    public (Complex Min, Complex Max) Bounds
        => Vertices.Tail.Fold((Min: Vertices[0], Max: Vertices[0]), static (box, point) => (
            new(double.Min(box.Min.Real, point.Real), double.Min(box.Min.Imaginary, point.Imaginary)),
            new(double.Max(box.Max.Real, point.Real), double.Max(box.Max.Imaginary, point.Imaginary))));

    public StationedPolyline Reversed() => new(Vertices.Rev().Strict(), Stations.Rev().Map(at => Length - at).Strict());

    public static Fin<StationedPolyline> Validated(Seq<Complex> vertices)
        => from finite in guard<Error>(vertices.ForAll(Complex.IsFinite), () => new GeometryReason.Range<Seq<Complex>>(vertices)).ToFin()
           let distinct = (vertices.Head.ToSeq() + vertices.Zip(vertices.Tail)
               .Choose(static pair => pair.First == pair.Second ? None : Some(pair.Second))).Strict()
           from enough in guard<Error>(distinct.Count >= 2, () => new GeometryReason.Cardinality<int>(distinct.Count)).ToFin()
           let stations = distinct.Zip(distinct.Tail, static (start, end) => Complex.Abs(end - start)).Scan(0d, static (at, step) => at + step).Strict()
           from lengths in guard<Error>(double.IsFinite(stations[^1]) && stations.Zip(stations.Tail).ForAll(static pair => pair.First < pair.Second),
               () => new GeometryReason.Range<double>(stations[^1])).ToFin()
           select new StationedPolyline(distinct, stations);

    public Complex At(double distance) => double.Clamp(distance, 0d, Length) switch {
        var clamped when double.IsFinite(clamped) => At(clamped, Lower(clamped)),
        _ => new(double.NaN, double.NaN),
    };

    public Complex TangentAt(double distance) {
        double clamped = double.Clamp(distance, 0d, Length);
        int segment = double.IsFinite(clamped) ? int.Min(Lower(clamped), Vertices.Count - 2) : -1;
        return segment >= 0
            ? (Vertices[segment + 1] - Vertices[segment]) / (Stations[segment + 1] - Stations[segment])
            : new(double.NaN, double.NaN);
    }

    public Option<(double Station, Complex At)> Closest(Complex point)
        => Complex.IsFinite(point) ? Optional(Vertices.Zip(Vertices.Tail).Select((pair, index) => {
            Complex delta = pair.Second - pair.First;
            double length = Stations[index + 1] - Stations[index];
            double portion = double.Clamp(((point - pair.First) / length).Dot(delta / length), 0d, 1d);
            Complex nearest = pair.First + portion * delta;
            return (Station: Stations[index] + portion * length, At: nearest);
        }).MinBy(row => Complex.Abs(row.At - point))) : None;

    public Seq<Complex> Between(double from, double to) => (double.Clamp(from, 0d, Length), double.Clamp(to, 0d, Length)) switch {
        var (first, last) when double.IsNaN(first) || double.IsNaN(last) => [],
        var (first, last) when first < last => Forward(first, last),
        var (first, last) when last < first => Forward(last, first).Rev(),
        var (at, _) when double.IsFinite(at) => Seq(At(at, Lower(at))),
        _ => [],
    };

    public Fin<StationedPolyline> Simplified(double tolerance)
        => guard<Error>(tolerance is >= 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(tolerance)).ToFin()
            .Bind(_ => Validated(toSeq(DouglasPeuckerLineSimplifier.Simplify(
                [.. Vertices.Map(static point => new Coordinate(point.Real, point.Imaginary))], tolerance)
                .Select(static point => new Complex(point.X, point.Y)))));

    private Seq<Complex> Forward(double first, double last) {
        int start = Lower(first);
        int end = Lower(last);
        int count = end - start - (Stations[end] == last ? 1 : 0);
        return At(first, start).Cons(Vertices.Skip(start + 1).Take(int.Max(0, count))).Add(At(last, end));
    }

    private Complex At(double distance, int start) => Stations[start] == distance ? Vertices[start]
        : Vertices[start] + (Vertices[start + 1] - Vertices[start]) * ((distance - Stations[start]) / (Stations[start + 1] - Stations[start]));

    private int Lower(double distance) => Stations.AsSpan().BinarySearch(distance) switch {
        >= 0 and var exact => exact,
        var insertion => ~insertion - 1,
    };
}
