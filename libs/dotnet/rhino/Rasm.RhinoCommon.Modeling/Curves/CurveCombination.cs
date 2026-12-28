using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record TweenMatch {
    public sealed record ControlPoints : TweenMatch;

    public sealed record Refit : TweenMatch;

    public sealed record Sampled(int Samples) : TweenMatch;
}

public closed record CurveCombination : IOperation<Seq<Curve>, Shapes<Curve>> {
    public sealed record Joined : CurveCombination {
        public bool PreserveDirection { get; init; }

        public bool Simple { get; init; }

        public Option<double> Gap { get; init; }
    }

    public sealed record Sorted : CurveCombination;

    public sealed record Outline : CurveCombination;

    public sealed record Tween(int Count) : CurveCombination {
        public TweenMatch Match { get; init; } = new TweenMatch.ControlPoints();
    }

    public sealed record Mean : CurveCombination;

    public sealed record Compatible : CurveCombination {
        public CurveRebuild Fit { get; init; } = new CurveRebuild.AsIs();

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
            (Outline, [_, ..]) =>
                (from initial in IO.lift(() => curves[0].PointAtEnd)
                 let order = curves.Tail.Scan((Curve: curves[0], Reversed: false, End: initial), static (prior, next) => {
                     (Point3d start, Point3d end) = (next.PointAtStart, next.PointAtEnd);
                     return prior.End.DistanceTo(end) < prior.End.DistanceTo(start) ? (next, true, start) : (next, false, end);
                 })
                 from copies in Scopes.Acquired(Scopes.Transfer(order.Map(static row => Directed(row.Curve, row.Reversed))))
                 let gaps = copies.Zip(copies.Tail.Add(copies[0]), static (before, after) => new Line(before.PointAtEnd, after.PointAtStart))
                 from bridges in Scopes.Acquired(Calls.Many<Curve>(() => gaps.Filter(line => line.Length > conditions.Tolerances.Absolute)
                     .Map(static line => new LineCurve(line)), minimum: 0))
                 from joined in new Joined { PreserveDirection = true }.Run(conditions, copies + bridges)
                 select joined with { Sources = joined.Sources.Map(inputs => inputs.Filter(index => index < curves.Count).Strict()).Strict() }).Bracket(),
            (Tween { Count: var count, Match: var match }, [var first, var second]) =>
                (from same in IO.lift(() => Curve.DoDirectionsMatch(first, second))
                 from aligned in same ? IO.pure(second) : Scopes.Acquired(Directed(second, reverse: true))
                 from tweens in Calls.Many(() => match switch {
                     TweenMatch.ControlPoints => Curve.CreateTweenCurves(first, aligned, count, conditions.Tolerances.Absolute),
                     TweenMatch.Refit => Curve.CreateTweenCurvesWithMatching(first, aligned, count, conditions.Tolerances.Absolute),
                     TweenMatch.Sampled { Samples: var samples } => Curve.CreateTweenCurvesWithSampling(first, aligned, count, samples, conditions.Tolerances.Absolute),
                 })
                 select new Shapes<Curve>(tweens)).Bracket(),
            (Mean, [var first, var second]) => Calls.Of(() => Curve.CreateMeanCurve(first, second, conditions.Tolerances.Angle)).Map(static mean => new Shapes<Curve>(mean)),
            (FromViews { First: var along, Second: var across }, [var first, var second]) =>
                Calls.Many(() => Curve.CreateCurve2View(first, second, along, across, conditions.Tolerances.Absolute, conditions.Tolerances.Angle))
                    .Map(static made => new Shapes<Curve>(made)),
            (Tween or Mean or FromViews, _) => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, curves.Count)),
            (Outline, _) => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Missing, curves.Count)),
            (Compatible { Fit.Settings: var fit } compatible, _) => Calls.Many<Curve>(() => NurbsCurve.MakeCompatible(
                curves, Conversions.Unset(compatible.Start), Conversions.Unset(compatible.End), (int)fit.Mode, fit.Points,
                fit.Mode is SweepRebuild.Refit ? fit.Accuracy : conditions.Tolerances.Absolute, conditions.Tolerances.Angle)).Map(static made => new Shapes<Curve>(made)),
        });

    private static IO<Curve> Directed(Curve curve, bool reverse) => Scopes.Transfer(Calls.Of(curve.DuplicateCurve), copy => when(reverse, Calls.Accepted(copy.Reverse)).As().Map(_ => copy));
}
