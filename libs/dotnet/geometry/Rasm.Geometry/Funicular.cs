using System.Numerics;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Load(Complex At, Complex Force) {
    internal bool IsFinite => Complex.IsFinite(At) && Complex.IsFinite(Force);

    public static Fin<Load> Weight(double measure, Complex centroid, double density) {
        double weight = measure * density;
        return guard<Error>(measure >= 0d && density >= 0d && double.IsFinite(weight) && Complex.IsFinite(centroid),
            () => new GeometryError.Range<(double, Complex, double)>((measure, centroid, density))).ToFin()
            .Map(_ => new Load(centroid, new Complex(0d, -weight)));
    }

    public static Fin<Load> Region(Seq<Complex> outline, double density)
        => from count in guard<Error>(outline.Count >= 3 && (outline.Count > 3 || outline[0] != outline[^1]),
               () => new GeometryError.Cardinality<int>(outline.Count)).ToFin()
           from finite in guard<Error>(outline.ForAll(Complex.IsFinite), () => new GeometryError.Range<Seq<Complex>>(outline)).ToFin()
           let origin = outline[0]
           let ring = outline[^1] == origin ? outline : outline.Add(origin)
           let local = ring.Map(point => point - origin).Strict()
           from extent in guard<Error>(local.ForAll(Complex.IsFinite), () => new GeometryError.Range<Seq<Complex>>(outline)).ToFin()
           let polygon = GeometryFactory.Default.CreatePolygon([.. local.Map(static point => new Coordinate(point.Real, point.Imaginary))])
           let area = polygon.Area
           from valid in guard<Error>(area is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<Seq<Complex>>(outline)).ToFin()
           from simple in guard<Error>(polygon.IsValid, () => new GeometryError.Shape<Seq<Complex>>(outline)).ToFin()
           let center = Centroid.GetCentroid(polygon)
           from load in Weight(area, origin + new Complex(center.X, center.Y), density)
           select load;

    internal static Seq<(Complex Force, double Moment)> Resultants(Seq<Load> loads, (Complex Origin, double Length, double Weight) scale)
        => loads.Scan((Force: Complex.Zero, Moment: 0d), (sum, load) => {
            Complex force = load.Force / scale.Weight;
            return (sum.Force + force, sum.Moment + ((load.At - scale.Origin) / scale.Length).Cross(force));
        }).Strict();
}

public sealed record Funicular {
    private Funicular(Seq<Complex> vertices, Seq<Complex> forces) => (Vertices, Forces) = (vertices, forces);

    public Seq<Complex> Vertices { get; }
    public Seq<Complex> Forces { get; }
    public double Horizontal => Forces[0].Real;
    public (Complex At, Complex Force) Start => (Vertices[0], Forces[0]);
    public (Complex At, Complex Force) End => (Vertices[^1], -Forces[^1]);

    public static Fin<Funicular> Through(Seq<Load> loads, Complex start, Complex end, double horizontal)
        => from valid in guard<Error>(loads.ForAll(static load => load.IsFinite), () => new GeometryError.Range<Seq<Load>>(loads)).ToFin()
           let scale = (Origin: end, Length: 1d, Weight: 1d)
           from polygon in Carried(loads, Load.Resultants(loads, scale), scale, start, end, horizontal)
           select polygon;

    internal static Fin<Funicular> Carried(Seq<Load> loads, Seq<(Complex Force, double Moment)> carried, (Complex Origin, double Length, double Weight) scale,
        Complex start, Complex end, double horizontal)
        => from valid in guard<Error>(Complex.IsFinite(start) && Complex.IsFinite(end) && double.IsFinite(horizontal),
            () => new GeometryError.Range<(Complex, Complex, double)>((start, end, horizontal))).ToFin()
           let chord = (start - end) / scale.Length
           from span in guard<Error>(chord.Real is not 0d && Complex.IsFinite(chord), () => new GeometryError.Degenerate<(Complex, Complex)>((start, end))).ToFin()
           let moment = carried[^1].Moment - ((end - scale.Origin) / scale.Length).Cross(carried[^1].Force)
           let reaction = new Complex(horizontal / scale.Weight, (chord.Imaginary * (horizontal / scale.Weight) - moment) / chord.Real)
           let initial = ((start - scale.Origin) / scale.Length).Cross(reaction)
           from polygon in Balanced(loads, carried, scale, start, end, reaction, initial, allowCollinear: false)
           select polygon;

    internal static Fin<Funicular> Balanced(Seq<Load> loads, Seq<(Complex Force, double Moment)> carried, (Complex Origin, double Length, double Weight) scale,
        Complex start, Complex end, Complex reaction, double moment, bool allowCollinear = true)
        => from finite in guard<Error>(Complex.IsFinite(start) && Complex.IsFinite(end) && Complex.IsFinite(reaction) && double.IsFinite(moment),
               () => new GeometryError.Range<(Complex, Complex, Complex, double)>((start, end, reaction, moment))).ToFin()
           let forces = carried.Map(sum => reaction + sum.Force).Strict()
           from vertices in loads.Map((load, index) => {
               Complex force = forces[index];
               Complex along = load.Force == Complex.Zero ? Complex.ImaginaryOne * force : load.Force / Complex.Abs(load.Force);
               double arm = moment + carried[index].Moment - ((load.At - scale.Origin) / scale.Length).Cross(force);
               double across = along.Cross(force);
               Complex vertex = allowCollinear && across is 0d && arm is 0d ? load.At : load.At + along * (arm / across) * scale.Length;
               return guard<Error>(Complex.IsFinite(vertex), () => new GeometryError.Degenerate<Complex>(vertex, index)).ToFin().Map(_ => vertex);
           }).Traverse(identity).As()
           let actual = forces.Map(force => scale.Weight * force).Strict()
           from balanced in guard<Error>(actual.ForAll(Complex.IsFinite), () => new GeometryError.Range<Seq<Complex>>(actual)).ToFin()
           select new Funicular(start.Cons(vertices).Add(end).Strict(), actual);
}
