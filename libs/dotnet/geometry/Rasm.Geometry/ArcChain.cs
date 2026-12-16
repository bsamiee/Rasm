using System.Numerics;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct PlanarCircle(Complex Center, double Radius) {
    public static Fin<PlanarCircle> Centered(Complex first, Complex second, Complex through, Complex direction) {
        Complex chord = second - first;
        Complex center = through + direction * ((Complex.Conjugate(chord) * ((first + second) / 2d - through)).Real / (Complex.Conjugate(chord) * direction).Real);
        return Fault.Unless(chord != Complex.Zero && double.IsFinite(center.Real) && double.IsFinite(center.Imaginary), GeometryReason.Degenerate, (first, second, through, direction))
            .Map(_ => new PlanarCircle(center, Complex.Abs(center - first)));
    }

    public Seq<Complex> Crossings(PlanarCircle other, double tolerance) {
        Complex axis = other.Center - Center;
        double distance = Complex.Abs(axis);
        double along = (distance * distance + Radius * Radius - other.Radius * other.Radius) / (2d * distance);
        Complex unit = axis / distance;
        return (Apart: distance - tolerance, Touching: double.Min(double.Abs(distance - Radius - other.Radius), double.Abs(distance - double.Abs(Radius - other.Radius))) - tolerance, Height: Radius * Radius - along * along) switch {
            ( <= 0d or double.NaN, _, _) => [],
            (_, <= 0d, _) => [Center + unit * along],
            (_, _, < 0d) => [],
            (_, _, var height) => [Center + unit * new Complex(along, double.Sqrt(height)), Center + unit * new Complex(along, -double.Sqrt(height))],
        };
    }

    public Seq<Complex> Crossings(Complex through, Complex direction, double tolerance) {
        Complex unit = direction / Complex.Abs(direction);
        Complex local = (through - Center) / unit;
        double half = double.Sqrt(double.Max(Radius * Radius - local.Imaginary * local.Imaginary, 0d));
        return (double.Abs(local.Imaginary) - Radius) switch {
            double.NaN => [],
            var gap when double.Abs(gap) <= tolerance => [through - unit * local.Real],
            > 0d => [],
            _ => [through - unit * (local.Real + half), through - unit * (local.Real - half)],
        };
    }
}

public readonly record struct CircularArc(Complex Center, Complex Start, double Sweep) {
    public PlanarCircle Circle => new(Center, Complex.Abs(Start - Center));

    public double Length => Circle.Radius * double.Abs(Sweep);

    public Complex End => At(1d);

    public CircularArc Reversed() => new(Center, End, -Sweep);

    public Complex At(double t) => Center + (Start - Center) * Complex.FromPolarCoordinates(1d, t * Sweep);

    public Complex Tangent(double t) => (At(t) - Center) * new Complex(0d, double.Sign(Sweep)) / Circle.Radius;

    public Option<double> Parameter(Complex at, double tolerance)
        => (Turn: (((at - Center) / (Start - Center)).Phase * double.Sign(Sweep) + double.Tau) % double.Tau, Reach: double.Abs(Sweep), Slip: tolerance / Circle.Radius) switch {
            var (turn, _, slip) when double.Tau - turn <= slip => 0d,
            var (turn, reach, slip) when turn <= reach + slip => double.Min(turn / reach, 1d),
            _ => None,
        };

    public Option<CircularArc> Offset(double distance)
        => (Circle.Radius - double.CopySign(distance, Sweep)) switch {
            > 0d and var radius => Some(this with { Start = Center + (Start - Center) * (radius / Circle.Radius) }),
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
    public static readonly ArcCorner Round = new(static (before, after, distance, tolerance) => Opened(before, after, distance, tolerance) ? Rounded(before, after, distance) : Crossed(before, after, tolerance));
    public static readonly ArcCorner Extended = new(static (before, after, _, tolerance) => Crossed(before, after, tolerance));
    public static readonly ArcCorner ByCurvature = new(static (before, after, distance, tolerance) =>
        Opened(before, after, distance, tolerance) && !(before.Sweep * distance < 0d && after.Sweep * distance < 0d) ? Rounded(before, after, distance) : Crossed(before, after, tolerance));

    [UseDelegateFromConstructor]
    internal partial Fin<Seq<CircularArc>> Closed(CircularArc before, CircularArc after, double distance, double tolerance);

    private static bool Opened(CircularArc before, CircularArc after, double distance, double tolerance)
        => (Complex.Conjugate(before.Tangent(1d)) * after.Tangent(0d)) switch {
            { Real: < 0d, Imaginary: var turn } when double.Abs(turn * distance) <= tolerance => true,
            { Imaginary: var turn } => turn * distance < 0d,
        };

    private static Fin<Seq<CircularArc>> Rounded(CircularArc before, CircularArc after, double distance) {
        Complex corner = before.End - Complex.ImaginaryOne * before.Tangent(1d) * distance;
        return Seq(before, new CircularArc(corner, before.End, double.CopySign(double.Abs(((after.Start - corner) / (before.End - corner)).Phase), -distance)), after);
    }

    private static Fin<Seq<CircularArc>> Crossed(CircularArc before, CircularArc after, double tolerance)
        => ((before.Circle.Crossings(after.Circle, tolerance), ((before.End - before.Center) / (after.Center - before.Center)).Imaginary) switch {
            ([var only], _) => Some(only),
            ([var left, _, ..], >= 0d) => Some(left),
            ([_, var right, ..], _) => Some(right),
            _ => Option<Complex>.None,
        })
            .ToFin(Fault.Of(GeometryReason.Degenerate, (before, after)))
            .Map(at => Seq(
                before with { Sweep = before.Sweep + ((at - before.Center) / (before.End - before.Center)).Phase },
                new CircularArc(after.Center, at, after.Sweep - ((at - after.Center) / (after.Start - after.Center)).Phase)));
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ArcChain {
    public Seq<CircularArc> Arcs { get; }

    public double Tolerance { get; }

    public Complex Start => Arcs[0].Start;

    public Complex End => Arcs[^1].End;

    public double Length => Arcs.Sum(static arc => arc.Length);

    public bool IsClosed => Complex.Abs(End - Start) <= Tolerance && Length > Tolerance;

    public ArcChain Reversed() => new(Arcs.Rev().Map(static arc => arc.Reversed()).Strict(), Tolerance);

    public Complex At(double along) => On(along) switch { (var arc, var t) => arc.At(t) };

    public Complex Tangent(double along) => On(along) switch { (var arc, var t) => arc.Tangent(t) };

    public Seq<double> Crossings(Complex through, Complex direction)
        => Measured.Bind(row => row.Arc.Circle.Crossings(through, direction, Tolerance)
            .Choose(at => row.Arc.Parameter(at, Tolerance))
            .Map(t => (row.Before + t * row.Arc.Length) / Length)).Strict();

    private Seq<(CircularArc Arc, double Before)> Measured => Arcs.Zip(Arcs.Scan(0d, static (sum, arc) => sum + arc.Length), static (arc, before) => (Arc: arc, Before: before));

    private (CircularArc Arc, double T) On(double along) {
        double reach = along * Length;
        (CircularArc arc, double before) = Measured.Find(row => row.Before + row.Arc.Length >= reach).IfNone(() => (Arcs[^1], Length - Arcs[^1].Length));
        return (arc, arc.Length switch {
            > 0d and var span => (reach - before) / span,
            _ => 0d,
        });
    }

    // --- [CONSTRUCTION]

    [MethodShape]
    public static Fin<ArcChain> Validated(Seq<CircularArc> arcs, double tolerance)
        => (Fault.Unless(!arcs.IsEmpty, GeometryReason.Count, arcs.Count),
            Fault.Unless(tolerance is > 0d and < double.PositiveInfinity, GeometryReason.Range, tolerance),
            arcs.Zip(arcs.Tail).Map((pair, index) => Fault.Unless(Complex.Abs(pair.First.End - pair.Second.Start) <= tolerance, GeometryReason.Shape, pair, index + 1)).Traverse(identity).As())
            .Apply((_, _, _) => new ArcChain(arcs.Tail.Fold(Seq(arcs[0]), (merged, arc) =>
                    Complex.Abs(merged[^1].Center - arc.Center) <= tolerance
                    && double.Abs(merged[^1].Circle.Radius - arc.Circle.Radius) <= tolerance
                    && double.Sign(merged[^1].Sweep) == double.Sign(arc.Sweep)
                        ? merged.Init.Add(merged[^1] with { Sweep = merged[^1].Sweep + arc.Sweep })
                        : merged.Add(arc)), tolerance))
            .As();

    public static Fin<ArcChain> About(Complex start, Seq<ArcTurn> turns, double tolerance)
        => turns.Zip(turns.Tail.Map(static turn => Some(turn.Center)).Add(None))
            .Map(static (pair, index) => (Turn: pair.First, Next: pair.Second, Index: index))
            .FoldM((Arcs: Seq<CircularArc>(), At: start, Heading: Option<Complex>.None), (state, row) => (row.Turn switch {
                    ArcTurn.To to => new CircularArc(to.Center, state.At, ((to.End - to.Center) / (state.At - to.Center)).Phase switch {
                        var sweep when sweep * to.Sense < 0d => sweep + to.Sense * double.Tau,
                        var sweep => sweep,
                    }),
                    ArcTurn.Tangent tangent => Struck(state.At, state.Heading, tangent.Center, row.Next, 1, row.Index, tolerance),
                    ArcTurn.Reversed reversed => Struck(state.At, state.Heading, reversed.Center, row.Next, -1, row.Index, tolerance),
                })
                .Map(arc => (state.Arcs.Add(arc), arc.End, Some(arc.Tangent(1d)))))
            .As()
            .Bind(chain => Validated(chain.Arcs, tolerance));

    public Fin<ArcChain> Joined(ArcChain next) => Validated(Arcs + next.Arcs, double.Max(Tolerance, next.Tolerance));

    public ArcChain Mirrored(Complex at, Complex direction) {
        Complex unit = direction / Complex.Abs(direction);
        return new(Arcs.Map(arc => new CircularArc(at + unit * Complex.Conjugate((arc.Center - at) / unit), at + unit * Complex.Conjugate((arc.Start - at) / unit), -arc.Sweep)).Strict(), Tolerance);
    }

    public Fin<ArcChain> Offset(double distance, ArcCorner corner) {
        Seq<(CircularArc Arc, int Index)> kept = Arcs.Map((arc, index) => arc.Offset(distance).Map(moved => (Arc: moved, Index: index))).Somes().Strict();
        return from ends in Fault.Unless(
                   IsClosed ? !kept.IsEmpty : kept.Head.Exists(static first => first.Index is 0) && kept.Last.Exists(last => last.Index == Arcs.Count - 1),
                   GeometryReason.Range, (distance, Arcs[0].Circle.Radius, Arcs[^1].Circle.Radius))
               from joined in kept.Zip(kept.Tail)
                   .FoldM(Seq(kept[0].Arc), (made, pair) => Cornered(corner, made[^1], pair.Second.Index - pair.First.Index, pair.Second.Arc, distance).Map(closed => made.Init + closed))
                   .As()
               from seamed in IsClosed && Complex.Abs(joined[^1].End - joined[0].Start) > Tolerance
                   ? Cornered(corner, joined[^1], kept[0].Index + Arcs.Count - kept[^1].Index, joined[0], distance).Map(closed => closed[^1].Cons(joined.Tail.Init) + closed.Init)
                   : joined
               from chain in Validated(seamed, Tolerance)
               select chain;
    }

    private Fin<Seq<CircularArc>> Cornered(ArcCorner corner, CircularArc before, int gap, CircularArc after, double distance)
        => (Complex.Abs(before.End - after.Start) <= Tolerance, gap) switch {
            (true, 1) => Seq(before, after),
            (false, 1) => corner.Closed(before, after, distance, Tolerance),
            _ => ArcCorner.Extended.Closed(before, after, distance, Tolerance),
        };

    // --- [TURNS]

    private static Fin<CircularArc> Struck(Complex at, Option<Complex> heading, Complex center, Option<Complex> next, int side, int index, double tolerance)
        => from incoming in heading.ToFin(Fault.Of(GeometryReason.Degenerate, center, index))
           from following in next.ToFin(Fault.Of(GeometryReason.Count, center, index))
           let axis = following - center
           let reach = Complex.Abs(axis)
           let radius = Complex.Abs(at - center)
           let travel = double.Sign((Complex.Conjugate(at - center) * incoming).Imaginary)
           from apart in Fault.Unless(reach > tolerance && travel is not 0, GeometryReason.Degenerate, (center, following), index)
           from sweep in toSeq(Seq(radius, -radius)
                   .Filter(along => double.Sign(along * (along - reach)) == side)
                   .Map(along => travel * ((axis / reach * along / (at - center)).Phase * travel % double.Tau + double.Tau) % double.Tau)
                   .OrderBy(static sweep => double.Abs(sweep)))
               .Head
               .ToFin(Fault.Of(GeometryReason.Degenerate, (center, following), index))
           select new CircularArc(center, at, sweep);
}
