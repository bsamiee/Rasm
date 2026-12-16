using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PlanarCircle(Complex Center, double Radius) {
    public static Fin<PlanarCircle> Centered(Complex first, Complex second, Complex through, Complex direction) {
        Complex chord = second - first;
        Complex center = through + direction * ((Complex.Conjugate(chord) * (first / 2d + second / 2d - through)).Real / (Complex.Conjugate(chord) * direction).Real);
        double radius = Complex.Abs(center - first);
        return guard<Error>(chord != Complex.Zero && Complex.IsFinite(center) && radius is > 0d and < double.PositiveInfinity,
            () => new GeometryError.Degenerate<(Complex, Complex, Complex, Complex)>((first, second, through, direction))).ToFin()
            .Map(_ => new PlanarCircle(center, radius));
    }

    public Seq<Complex> Crossings(PlanarCircle other, double tolerance) {
        Complex axis = other.Center - Center;
        double distance = Complex.Abs(axis);
        double outer = distance - Radius - other.Radius;
        double inner = double.Abs(Radius - other.Radius) - distance;
        return distance > tolerance && double.IsFinite(distance)
            ? Chord(axis / distance, distance / 2d + (Radius - other.Radius) / distance * (Radius / 2d + other.Radius / 2d), double.Max(inner, outer), tolerance)
            : [];
    }

    public Seq<Complex> Crossings(Complex through, Complex direction, double tolerance) {
        Complex normal = Complex.ImaginaryOne * direction / Complex.Abs(direction);
        double along = (Complex.Conjugate(normal) * (through - Center)).Real;
        return Chord(normal, along, double.Abs(along) - Radius, tolerance);
    }

    private Seq<Complex> Chord(Complex normal, double along, double gap, double tolerance) {
        Complex middle = Center + normal * along;
        double projection = double.Abs(along / Radius);
        Complex half = normal * Complex.ImaginaryOne * (Radius * double.Sqrt(double.Max(0d, (1d - projection) * (1d + projection))));
        return gap switch {
            _ when !(gap <= tolerance && Complex.IsFinite(middle)) => [],
            _ when gap >= -tolerance || half == Complex.Zero => [middle],
            _ => [middle + half, middle - half],
        };
    }
}

public sealed record CircularArc(Complex Center, Complex Start, double Sweep) {
    public PlanarCircle Circle => new(Center, Complex.Abs(Start - Center));

    public double Length => Circle.Radius * double.Abs(Sweep);

    public Complex End => At(1d);

    public CircularArc Reversed() => new(Center, End, -Sweep);

    public Complex At(double t) => Center + (Start - Center) * Complex.FromPolarCoordinates(1d, t * Sweep);

    public Complex Tangent(double t) => (At(t) - Center) * new Complex(0d, double.Sign(Sweep)) / Circle.Radius;

    public Option<double> Parameter(Complex at, double tolerance) {
        double radius = Circle.Radius;
        double reach = double.Abs(Sweep);
        return (radius, reach) switch {
            ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity) when double.Abs(Complex.Abs(at - Center) - radius) <= tolerance
                => Euclid.Modulus(((at - Center) / (Start - Center)).Phase * double.Sign(Sweep), double.Tau) switch {
                    var turn when double.Min(turn, double.Tau - turn) * radius <= tolerance => 0d,
                    var turn when double.Abs(turn - reach) * radius <= tolerance => 1d,
                    var turn when turn < reach => turn / reach,
                    _ => None,
                },
            _ => None,
        };
    }

    public Option<CircularArc> Offset(double distance)
        => Circle.Radius switch {
            > 0d and < double.PositiveInfinity and var radius when double.IsFinite(Sweep) && Sweep is not 0d
                && radius - double.Sign(Sweep) * distance is > 0d and < double.PositiveInfinity and var moved
                => Some(this with { Start = Center + (Start - Center) / radius * moved }),
            _ => None,
        };
}

public closed record ArcTurn {
    public abstract Complex Center { get; init; }

    public sealed record To(Complex Center, Complex End) : ArcTurn {
        public int Sense { get; init; }
    }

    public sealed record Tangent(Complex Center) : ArcTurn;

    public sealed record Reversed(Complex Center) : ArcTurn;
}

[SmartEnum]
public sealed partial class ArcCorner {
    public static readonly ArcCorner Round = new(static (_, _, _) => true);
    public static readonly ArcCorner Extended = new(static (_, _, _) => false);
    public static readonly ArcCorner ByCurvature = new(static (before, after, distance) => before.Sweep * distance >= 0d || after.Sweep * distance >= 0d);

    [UseDelegateFromConstructor]
    internal partial bool Fillet(CircularArc before, CircularArc after, double distance);

    internal Fin<Seq<CircularArc>> Join(CircularArc before, CircularArc after, double distance, double tolerance) {
        Complex end = before.End;
        Complex incoming = before.Tangent(1d);
        Complex turn = Complex.Conjugate(incoming) * after.Tangent(0d);
        bool open = turn.Imaginary * distance < 0d || (turn.Real < 0d && double.Abs(turn.Imaginary * distance) <= tolerance);
        Complex center = end - Complex.ImaginaryOne * incoming * distance;
        return (Complex.Abs(end - after.Start) <= tolerance, open && Fillet(before, after, distance)) switch {
            (true, _) => Seq(before, after),
            (_, true) => Seq(before, new CircularArc(center, end, double.CopySign(double.Abs(((after.Start - center) / (end - center)).Phase), -distance)), after),
            _ => (before.Circle.Crossings(after.Circle, tolerance) switch {
                [var only] => Some(only),
                [var left, var right] => Some(((end - before.Center) / (after.Center - before.Center)).Imaginary >= 0d ? left : right),
                _ => Option<Complex>.None,
            })
                .ToFin(new GeometryError.Degenerate<(CircularArc, CircularArc)>((before, after)))
                .Map(at => Seq(
                    before with { Sweep = before.Sweep + ((at - before.Center) / (end - before.Center)).Phase },
                    new CircularArc(after.Center, at, after.Sweep - ((at - after.Center) / (after.Start - after.Center)).Phase))),
        };
    }
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ArcChain {
    public Seq<CircularArc> Arcs { get; }

    public double Tolerance { get; }

    public Complex Start => Arcs[0].Start;

    public Complex End => Arcs[^1].End;

    public double Length => Reached[^1];

    public bool IsClosed => Complex.Abs(End - Start) <= Tolerance && Length > Tolerance;

    public ArcChain Reversed() => new(Arcs.Rev().Map(static arc => arc.Reversed()).Strict(), Tolerance);

    public Complex At(double along) {
        (CircularArc arc, double t) = On(along);
        return arc.At(t);
    }

    public Complex Tangent(double along) {
        (CircularArc arc, double t) = On(along);
        return arc.Tangent(t);
    }

    public Seq<double> Crossings(Complex through, Complex direction) {
        bool closed = IsClosed;
        return Arcs.Map(static (arc, index) => (Arc: arc, Index: index)).Bind(row =>
            row.Arc.Circle.Crossings(through, direction, Tolerance)
                .Choose(at => row.Arc.Parameter(at, Tolerance))
                .Bind(first => {
                    double reach = double.Abs(row.Arc.Sweep);
                    return toSeq(Enumerable.InfiniteSequence(0, 1)
                        .Select(turn => first + turn * double.Tau / reach)
                        .TakeWhile(t => t <= 1d)
                        .Select(t => double.Lerp(Reached[row.Index], Reached[row.Index + 1], t) / Length));
                }))
            .Map(t => t is 1d && closed ? 0d : t)
            .Distinct().Strict();
    }

    [IgnoreMember]
    private double[] Reached => field ??= [.. Arcs.Scan(0d, static (sum, arc) => sum + arc.Length)];

    private (CircularArc Arc, double T) On(double along) {
        double reach = along * Length;
        int found = Reached.AsSpan(1).BinarySearch(reach);
        int index = int.Min(found < 0 ? ~found : found, Arcs.Count - 1);
        return (Arcs[index], (reach - Reached[index]) / (Reached[index + 1] - Reached[index]));
    }

    // --- [CONSTRUCTION]

    [MethodShape]
    public static Fin<ArcChain> Validated(Seq<CircularArc> arcs, double tolerance)
        => from valid in (guard<Error>(!arcs.IsEmpty, () => new GeometryError.Cardinality<int>(arcs.Count)).ToFin(),
                guard<Error>(tolerance is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(tolerance)).ToFin(),
                arcs.Map(static (arc, index) => guard<Error>(arc.Length is > 0d and < double.PositiveInfinity && Complex.IsFinite(arc.End),
                    () => new GeometryError.Degenerate<CircularArc>(arc, index)).ToFin()).Traverse(identity).As(),
                arcs.Zip(arcs.Tail).Map((pair, index) =>
                    guard<Error>(Complex.Abs(pair.First.End - pair.Second.Start) <= tolerance,
                        () => new GeometryError.Shape<(CircularArc, CircularArc)>(pair, index + 1)).ToFin()).Traverse(identity).As())
               .Apply(static (_, _, _, _) => unit).As()
           let merged = arcs.Tail.Fold(Seq(arcs[0]), (held, arc) =>
               Complex.Abs(held[^1].Center - arc.Center) <= tolerance
               && double.Abs(held[^1].Circle.Radius - arc.Circle.Radius) <= tolerance
               && double.Sign(held[^1].Sweep) == double.Sign(arc.Sweep)
                   ? held.Init.Add(held[^1] with { Sweep = held[^1].Sweep + arc.Sweep })
                   : held.Add(arc))
           let chain = new ArcChain(merged, tolerance)
           from measured in guard<Error>(double.IsFinite(chain.Length) && chain.Reached.Zip(chain.Reached.Skip(1)).All(static pair => pair.First < pair.Second),
               () => new GeometryError.Range<double>(chain.Length)).ToFin()
           select chain;

    public static Fin<ArcChain> About(Complex start, Seq<ArcTurn> turns, double tolerance)
        => turns.Map(static (turn, index) => (Turn: turn, Index: index))
            .FoldM(Seq<CircularArc>(), (arcs, row) => {
                Complex at = arcs.IsEmpty ? start : arcs[^1].End;
                Complex radial = at - row.Turn.Center;
                double radius = Complex.Abs(radial);
                return row.Turn switch {
                    ArcTurn.To to when to.Sense is < -1 or > 1 => new GeometryError.Range<int>(to.Sense, row.Index),
                    ArcTurn.To to when !(double.Abs(Complex.Abs(to.End - to.Center) - radius) <= tolerance)
                        => new GeometryError.Shape<(Complex, ArcTurn.To)>((at, to), row.Index),
                    ArcTurn.To to when Complex.Abs(to.End - at) <= tolerance => arcs,
                    ArcTurn.To to => arcs.Add(new CircularArc(to.Center, at, ((to.End - to.Center) / radial).Phase switch {
                        var sweep when sweep * to.Sense < 0d => sweep + to.Sense * double.Tau,
                        var sweep => sweep,
                    })),
                    ArcTurn.Tangent or ArcTurn.Reversed =>
                        from incoming in arcs.Last.ToFin(new GeometryError.Degenerate<Complex>(row.Turn.Center, row.Index))
                        from next in turns.At(row.Index + 1).ToFin(new GeometryError.Cardinality<Complex>(row.Turn.Center, row.Index))
                        let axis = next.Center - row.Turn.Center
                        let reach = Complex.Abs(axis)
                        let cross = radial.Cross(incoming.Tangent(1d))
                        from apart in guard<Error>(reach > tolerance && double.IsFinite(reach) && double.IsFinite(cross) && cross is not 0d,
                            () => new GeometryError.Degenerate<(Complex, Complex)>((row.Turn.Center, next.Center), row.Index)).ToFin()
                        let travel = double.Sign(cross)
                        let candidates = (row.Turn is ArcTurn.Reversed, radius.CompareTo(reach)) switch {
                            (true, < 0) => Seq(radius),
                            (true, _) => [],
                            (false, > 0) => Seq(radius, -radius),
                            (false, _) => Seq(-radius),
                        }
                        from sweep in toSeq(candidates
                                .Map(along => travel * Euclid.Modulus((axis / reach * along / radial).Phase * travel, double.Tau))
                                .OrderBy(static sweep => double.Abs(sweep)))
                            .Head.ToFin(new GeometryError.Degenerate<(Complex, Complex)>((row.Turn.Center, next.Center), row.Index))
                        select arcs.Add(new CircularArc(row.Turn.Center, at, sweep)),
                };
            }).As()
            .Bind(arcs => Validated(arcs, tolerance));

    public Fin<ArcChain> Joined(ArcChain next) => Validated(Arcs + next.Arcs, double.Max(Tolerance, next.Tolerance));

    public Fin<ArcChain> Mirrored(Complex at, Complex direction) {
        double length = Complex.Abs(direction);
        Complex axis = direction / length;
        Complex rotation = axis * axis;
        Complex Reflect(Complex point) => at + rotation * Complex.Conjugate(point - at);
        return guard<Error>(Complex.IsFinite(at) && length is > 0d and < double.PositiveInfinity, () => new GeometryError.Degenerate<(Complex, Complex)>((at, direction))).ToFin()
            .Bind(_ => Validated(Arcs.Map(arc => new CircularArc(Reflect(arc.Center), Reflect(arc.Start), -arc.Sweep)), Tolerance));
    }

    public Fin<ArcChain> Offset(double distance, ArcCorner corner) {
        Seq<(CircularArc Arc, int Index)> kept = Arcs.Map((arc, index) => arc.Offset(distance).Map(moved => (Arc: moved, Index: index))).Somes().Strict();
        return from ends in guard<Error>(
                   IsClosed ? !kept.IsEmpty : kept.Head.Exists(static first => first.Index is 0) && kept.Last.Exists(last => last.Index == Arcs.Count - 1),
                       () => new GeometryError.Range<(double, double, double)>((distance, Arcs[0].Circle.Radius, Arcs[^1].Circle.Radius))).ToFin()
               from joined in kept.Zip(kept.Tail).FoldM(Seq(kept[0].Arc), (made, pair) =>
                   (pair.Second.Index == pair.First.Index + 1 ? corner : ArcCorner.Extended)
                       .Join(made[^1], pair.Second.Arc, distance, Tolerance).Map(closed => made.Init + closed)).As()
               from seamed in IsClosed && Complex.Abs(joined[^1].End - joined[0].Start) > Tolerance
                   ? (kept[0].Index is 0 && kept[^1].Index == Arcs.Count - 1 ? corner : ArcCorner.Extended)
                       .Join(joined[^1], joined[0], distance, Tolerance).Map(closed => closed[^1].Cons(joined.Tail.Init) + closed.Init)
                   : joined
               from chain in Validated(seamed, Tolerance)
               select chain;
    }
}
