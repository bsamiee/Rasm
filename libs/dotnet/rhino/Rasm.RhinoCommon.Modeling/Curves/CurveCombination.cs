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
                from directed in Scopes.Transfer(order.Map(segment => CurveChain.Directed(curves[segment.CurveId], segment.Reversed)))
                select new Shapes<Curve>(directed) { Sources = order.Map(static segment => Seq(segment.CurveId)).Strict() },
            (Tween { Count: var count, Match: var match }, [var first, var second]) =>
                (from same in IO.lift(() => Curve.DoDirectionsMatch(first, second))
                 from aligned in same ? IO.pure(second) : Scopes.Acquired(CurveChain.Directed(second, reverse: true))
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
            (Compatible compatible, _) => Calls.Many<Curve>(() => {
                (SweepRebuild mode, int points, double accuracy) = CurveRebuild.Settings(compatible.Fit);
                return NurbsCurve.MakeCompatible(curves, Conversions.Unset(compatible.Start), Conversions.Unset(compatible.End), (int)mode, points,
                    mode is SweepRebuild.Refit ? accuracy : conditions.Tolerances.Absolute, conditions.Tolerances.Angle);
            }).Map(static made => new Shapes<Curve>(made)),
        });
}
