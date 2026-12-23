using System.Numerics;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;

namespace Rasm.Geometry.Statics;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Load(Complex At, Complex Force) {
    internal bool IsFinite => Complex.IsFinite(At) && Complex.IsFinite(Force);

    public static Fin<Load> Weight(double measure, Complex centroid, double density)
        => guard<Error>(measure >= 0d && density >= 0d && double.IsFinite(measure * density) && Complex.IsFinite(centroid),
                () => new GeometryReason.Range<(double, Complex, double)>((measure, centroid, density))).ToFin()
            .Map(_ => new Load(centroid, new Complex(0d, -measure * density)));

    public static Fin<Load> Region(Seq<Complex> outline, double density)
        => from shaped in (guard<Error>(outline.Count >= 3 && (outline.Count > 3 || outline[0] != outline[^1]),
                       () => new GeometryReason.Cardinality<int>(outline.Count)).ToFin(),
                   guard<Error>(outline.ForAll(Complex.IsFinite), () => new GeometryReason.Range<Seq<Complex>>(outline)).ToFin())
               .Apply(static (_, _) => unit).As()
           let origin = outline[0]
           let local = (outline[^1] == origin ? outline : outline.Add(origin)).Map(point => point - origin).Strict()
           from extent in guard<Error>(local.ForAll(Complex.IsFinite), () => new GeometryReason.Range<Seq<Complex>>(outline)).ToFin()
           let polygon = GeometryFactory.Default.CreatePolygon([.. local.Map(static point => new Coordinate(point.Real, point.Imaginary))])
           let area = polygon.Area
           from valid in (guard<Error>(area is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<Seq<Complex>>(outline)).ToFin(),
                   guard<Error>(polygon.IsValid, () => new GeometryReason.Shape<Seq<Complex>>(outline)).ToFin())
               .Apply(static (_, _) => unit).As()
           let center = Centroid.GetCentroid(polygon)
           from load in Weight(area, origin + new Complex(center.X, center.Y), density)
           select load;
}

internal sealed class Loading(Seq<Load> loads, Complex origin, double length, double weight) {
    public Seq<Load> Loads { get; } = loads;

    public Complex Origin { get; } = origin;

    public double Length { get; } = length;

    public double Weight { get; } = weight;

    public Seq<(Complex Force, double Moment)> Carried { get; } = loads.Scan((Force: Complex.Zero, Moment: 0d), (sum, load) =>
        (sum.Force + load.Force / weight, sum.Moment + ((load.At - origin) / length).Cross(load.Force / weight))).Strict();

    public Complex Local(Complex point) => (point - Origin) / Length;
}

public sealed record Funicular {
    public Seq<Complex> Vertices { get; }
    public Seq<Complex> Forces { get; }

    private Funicular(Seq<Complex> vertices, Seq<Complex> forces) => (Vertices, Forces) = (vertices, forces);

    public double Horizontal => Forces[0].Real;
    public (Complex At, Complex Force) Start => (Vertices[0], Forces[0]);
    public (Complex At, Complex Force) End => (Vertices[^1], -Forces[^1]);

    public static Fin<Funicular> Through(Seq<Load> loads, Complex start, Complex end, double horizontal)
        => guard<Error>(loads.ForAll(static load => load.IsFinite), () => new GeometryReason.Range<Seq<Load>>(loads)).ToFin()
            .Bind(_ => Carried(new Loading(loads, end, 1d, 1d), start, end, horizontal));

    internal static Fin<Funicular> Carried(Loading loading, Complex start, Complex end, double horizontal)
        => from valid in guard<Error>(Complex.IsFinite(start) && Complex.IsFinite(end) && double.IsFinite(horizontal),
               () => new GeometryReason.Range<(Complex, Complex, double)>((start, end, horizontal))).ToFin()
           let chord = (start - end) / loading.Length
           from span in guard<Error>(chord.Real is not 0d && Complex.IsFinite(chord), () => new GeometryReason.Degenerate<(Complex, Complex)>((start, end))).ToFin()
           let total = loading.Carried[^1]
           let moment = total.Moment - loading.Local(end).Cross(total.Force)
           let thrust = horizontal / loading.Weight
           let reaction = new Complex(thrust, (chord.Imaginary * thrust - moment) / chord.Real)
           from polygon in Balanced(loading, start, end, reaction, loading.Local(start).Cross(reaction), allowCollinear: false)
           select polygon;

    internal static Fin<Funicular> Balanced(Loading loading, Complex start, Complex end, Complex reaction, double moment, bool allowCollinear = true)
        => from finite in guard<Error>(Complex.IsFinite(start) && Complex.IsFinite(end) && Complex.IsFinite(reaction) && double.IsFinite(moment),
               () => new GeometryReason.Range<(Complex, Complex, Complex, double)>((start, end, reaction, moment))).ToFin()
           let forces = loading.Carried.Map(sum => reaction + sum.Force).Strict()
           from vertices in loading.Loads.Map((load, index) => Kink(loading, load, forces[index], moment + loading.Carried[index].Moment, allowCollinear, index))
               .Traverse(identity).As()
           let actual = forces.Map(force => loading.Weight * force).Strict()
           from balanced in guard<Error>(actual.ForAll(Complex.IsFinite), () => new GeometryReason.Range<Seq<Complex>>(actual)).ToFin()
           select new Funicular(start.Cons(vertices).Add(end).Strict(), actual);

    private static Fin<Complex> Kink(Loading loading, Load load, Complex force, double moment, bool allowCollinear, int index) {
        Complex along = Complex.Abs(load.Force) switch {
            0d => Complex.ImaginaryOne * force,
            var magnitude => load.Force / magnitude,
        };
        double arm = moment - loading.Local(load.At).Cross(force);
        double across = along.Cross(force);
        Complex vertex = (allowCollinear, across, arm) switch {
            (true, 0d, 0d) => load.At,
            _ => load.At + along * (arm / across) * loading.Length,
        };
        return guard<Error>(Complex.IsFinite(vertex), () => new GeometryReason.Degenerate<Complex>(vertex, index)).ToFin().Map(_ => vertex);
    }
}
