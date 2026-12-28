using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CurveChain : ISingleOperation<Seq<Curve>, Curve> {
    public Option<Point3d> From { get; init; }

    public Option<Point3d> To { get; init; }

    public bool Closed { get; init; }

    public bool PreserveDirection { get; init; }

    public IO<Curve> Run(Conditions conditions, Seq<Curve> curves)
        => Calls.OnGeometry([.. curves], IO.lift(Fault.Unless(!curves.IsEmpty, RhinoReason.Missing, nameof(curves)))
            .Bind(_ => Scopes.Transfer(Appended(Steps(conditions.Tolerances.Absolute, curves)), chain =>
                when(Closed, Calls.Accepted(() => chain.MakeClosed(conditions.Tolerances.Absolute))).As().Map(_ => chain))));

    private Seq<IO<Curve>> Steps(double tolerance, Seq<Curve> curves) {
        Point3d start = From.IfNone(curves[0].PointAtStart);
        Seq<(Curve Curve, bool Reversed, Point3d Before, Point3d Start, Point3d End)> steps = curves
            .Scan((Curve: curves[0], Reversed: false, Before: start, Start: start, End: start), (prior, next) => {
                (Point3d head, Point3d tail) = (next.PointAtStart, next.PointAtEnd);
                return !PreserveDirection && prior.End.DistanceTo(tail) < prior.End.DistanceTo(head)
                    ? (next, true, prior.End, tail, head)
                    : (next, false, prior.End, head, tail);
            }).Tail.Strict();
        Seq<Point3d> stops = (To.ToSeq() + (Closed ? Seq(start) : [])).Strict();
        return (steps.Bind(step => Bridge(step.Before, step.Start).Add(Directed(step.Curve, step.Reversed)))
            + steps[^1].End.Cons(stops).Zip(stops).Bind(gap => Bridge(gap.First, gap.Second))).Strict();

        Seq<IO<Curve>> Bridge(Point3d from, Point3d to) => from.DistanceTo(to) > tolerance ? [Calls.Of<Curve>(() => new LineCurve(from, to))] : [];
    }

    internal static IO<Curve> Directed(Curve curve, bool reverse)
        => Scopes.Transfer(Calls.Of(curve.DuplicateCurve), copy => when(reverse, Calls.Accepted(copy.Reverse)).As().Map(_ => copy));

    internal static IO<Curve> Appended(Seq<IO<Curve>> pieces)
        => pieces is [var only] ? only : Scopes.Transfer(static () => new PolyCurve(), chain => pieces
            .IterM(next => Scopes.Acquired(next).Bind(piece => Calls.Accepted(() => chain.Append(piece))).Bracket())
            .Bind(_ => IO.lift(() => {
                chain.RemoveNesting();
                return Calls.Validated<Curve>(chain, chain.ObjectType);
            })));
}
