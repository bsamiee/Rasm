using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class TweenFit {
    public static readonly TweenFit ControlPoints = new(Curve.CreateTweenCurves);
    public static readonly TweenFit Refit = new(Curve.CreateTweenCurvesWithMatching);

    [UseDelegateFromConstructor]
    internal partial Curve[]? Between(Curve first, Curve second, int count, double tolerance);
}

public readonly union TweenMatch(TweenFit, int);

public closed record CurveCombination : IOperation<Seq<Curve>, Shapes<Curve>> {
    public sealed record Joined : CurveCombination {
        public bool PreserveDirection { get; init; }

        public bool Simple { get; init; }

        public Option<double> Gap { get; init; }
    }

    public sealed record Sorted : CurveCombination;

    public sealed record Chained : CurveCombination {
        public Option<Point3d> From { get; init; }

        public Option<Point3d> To { get; init; }

        public bool Closed { get; init; }

        public bool PreserveDirection { get; init; }
    }

    public sealed record Tween(int Count) : CurveCombination {
        public TweenMatch Match { get; init; } = TweenFit.ControlPoints;
    }

    public sealed record Mean : CurveCombination;

    public sealed record Compatible : CurveCombination {
        public Option<CurveRebuild> Fit { get; init; }

        public Option<Point3d> Start { get; init; }

        public Option<Point3d> End { get; init; }
    }

    public sealed record FromViews(Vector3d First, Vector3d Second) : CurveCombination;

    public IO<Shapes<Curve>> Run(Conditions conditions, Seq<Curve> curves)
        => Calls.OnGeometry(curves.Map(static GeometryBase (curve) => curve), (this, curves) switch {
            (Joined { PreserveDirection: var preserve, Simple: var simple, Gap: var gap }, _) =>
                Shapes<Curve>.Mapped(curves.Count, () => (Curve.JoinCurves(curves, gap.IfNone(conditions.Tolerances.Absolute), preserve, simple, out int[] key), key),
                    minimum: curves.IsEmpty ? 0 : 1),
            (Sorted, _) =>
                from sorted in Calls.Accepted(() => (Curve.SortCurves([.. curves], conditions.Tolerances.Absolute, out IList<IList<Curve.SortedSegment>> groups), groups))
                let order = toSeq(sorted.SelectMany(static segments => segments)).Strict()
                from directed in Scopes.Transfer(order.Map(segment => Directed(curves[segment.CurveId], segment.Reversed)))
                select new Shapes<Curve>(directed) { Sources = order.Map(static segment => Seq(segment.CurveId)).Strict() },
            (Chained chain, [_, ..]) =>
                (from start in IO.lift(() => chain.From.IfNone(curves[0].PointAtStart))
                 let order = curves.Scan((Curve: curves[0], Reversed: false, End: start), (prior, next) => {
                     (Point3d head, Point3d tail) = (next.PointAtStart, next.PointAtEnd);
                     return !chain.PreserveDirection && prior.End.DistanceTo(tail) < prior.End.DistanceTo(head) ? (next, true, head) : (next, false, tail);
                 }).Tail
                 from copies in Scopes.Acquired(Scopes.Transfer(order.Map(static row => Directed(row.Curve, row.Reversed))))
                 let stops = chain.To.ToSeq() + (chain.Closed ? Seq(chain.From.IfNone(copies[0].PointAtStart)) : [])
                 let arrivals = copies.Map(static copy => copy.PointAtStart)
                 let gaps = (chain.From.ToSeq() + copies.Map(static copy => copy.PointAtEnd) + stops)
                     .Zip((chain.From.IsSome ? arrivals : arrivals.Tail) + stops, static (before, after) => new Line(before, after))
                 from bridges in Scopes.Acquired(Calls.Many<Curve>(() => gaps.Filter(line => line.Length > conditions.Tolerances.Absolute)
                     .Map(static line => new LineCurve(line)), minimum: 0))
                 from joined in new Joined { PreserveDirection = true }.Run(conditions, copies + bridges)
                 select joined with { Sources = joined.Sources.Map(inputs => inputs.Filter(index => index < curves.Count).Strict()).Strict() }).Bracket(),
            (Tween { Count: var count, Match: var match }, [var first, var second]) =>
                (from same in IO.lift(() => Curve.DoDirectionsMatch(first, second))
                 from aligned in same ? IO.pure(second) : Scopes.Acquired(Directed(second, reverse: true))
                 from tweens in Calls.Many(() => match switch {
                     TweenFit fit => fit.Between(first, aligned, count, conditions.Tolerances.Absolute),
                     int samples => Curve.CreateTweenCurvesWithSampling(first, aligned, count, samples, conditions.Tolerances.Absolute),
                     null => null,
                 })
                 select new Shapes<Curve>(tweens)).Bracket(),
            (Mean, [var first, var second]) => Calls.Of(() => Curve.CreateMeanCurve(first, second, conditions.Tolerances.Angle)).Map(static mean => new Shapes<Curve>(mean)),
            (FromViews { First: var along, Second: var across }, [var first, var second]) =>
                Calls.Many(() => Curve.CreateCurve2View(first, second, along, across, conditions.Tolerances.Absolute, conditions.Tolerances.Angle))
                    .Map(static made => new Shapes<Curve>(made)),
            (Tween or Mean or FromViews, _) => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, curves.Count)),
            (Chained, _) => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Missing, curves.Count)),
            (Compatible compatible, _) => Calls.Many<Curve>(() => {
                (SweepRebuild mode, int points, double accuracy) = CurveRebuild.Settings(compatible.Fit);
                return NurbsCurve.MakeCompatible(curves, Conversions.Unset(compatible.Start), Conversions.Unset(compatible.End), (int)mode, points,
                    mode is SweepRebuild.Refit ? accuracy : conditions.Tolerances.Absolute, conditions.Tolerances.Angle);
            }).Map(static made => new Shapes<Curve>(made)),
        });

    private static IO<Curve> Directed(Curve curve, bool reverse) => Scopes.Transfer(Calls.Of(curve.DuplicateCurve), copy => when(reverse, Calls.Accepted(copy.Reverse)).As().Map(_ => copy));
}
