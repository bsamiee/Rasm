using System.Numerics;

namespace Rasm.Geometry.Statics;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class Loading(Seq<Load> loads, Complex origin, double length, double weight) {
    public Seq<Load> Loads { get; } = loads;
    public Complex Origin { get; } = origin;
    public double Length { get; } = length;
    public double Weight { get; } = weight;

    public Seq<(Complex Force, double Moment)> Carried { get; } = loads.Scan((Force: Complex.Zero, Moment: 0d), (sum, load) => {
        Complex force = load.Force / weight;
        return (sum.Force + force, sum.Moment + ((load.At - origin) / length).Cross(force));
    }).Strict();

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
        => Fault.Unless(loads.ForAll(static load => load.IsFinite), GeometryReason.OutOfRange, loads)
            .Bind(_ => Carried(new Loading(loads, end, 1d, 1d), start, end, horizontal));

    internal static Fin<Funicular> Carried(Loading loading, Complex start, Complex end, double horizontal)
        => from valid in Fault.Unless(Complex.IsFinite(start) && Complex.IsFinite(end) && double.IsFinite(horizontal), GeometryReason.OutOfRange, (start, end, horizontal))
           let chord = (start - end) / loading.Length
           from span in Fault.Unless(chord.Real is not 0d && Complex.IsFinite(chord), GeometryReason.Degenerate, (start, end))
           let total = loading.Carried[^1]
           let moment = total.Moment - loading.Local(end).Cross(total.Force)
           let thrust = horizontal / loading.Weight
           let reaction = new Complex(thrust, (chord.Imaginary * thrust - moment) / chord.Real)
           from polygon in Balanced(loading, start, end, reaction, loading.Local(start).Cross(reaction), allowCollinear: false)
           select polygon;

    internal static Fin<Funicular> Balanced(Loading loading, Complex start, Complex end, Complex reaction, double moment, bool allowCollinear = true)
        => from finite in Fault.Unless(Complex.IsFinite(start) && Complex.IsFinite(end) && Complex.IsFinite(reaction) && double.IsFinite(moment),
               GeometryReason.OutOfRange, (start, end, reaction, moment))
           let forces = loading.Carried.Map(sum => reaction + sum.Force).Strict()
           from vertices in loading.Loads.Map((load, index) => Kink(loading, load, forces[index], moment + loading.Carried[index].Moment, allowCollinear, index))
               .Traverse(identity).As()
           let actual = forces.Map(force => loading.Weight * force).Strict()
           from balanced in Fault.Unless(actual.ForAll(Complex.IsFinite), GeometryReason.OutOfRange, actual)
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
        return Fault.Ensure(vertex, Complex.IsFinite, GeometryReason.Degenerate, index);
    }
}
