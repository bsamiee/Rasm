using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public closed record TweenMatch {
    public sealed record ControlPoints : TweenMatch;

    public sealed record Refit : TweenMatch;

    public sealed record Sampled(int Samples) : TweenMatch;
}

public closed record CurveCombination : IOperation<Seq<Curve>, Shapes<Curve>> {

    // --- [CASES]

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
        public Option<int> Points { get; init; }

        public Option<double> Accuracy { get; init; }
    }

    public sealed record FromViews(Vector3d First, Vector3d Second) : CurveCombination;

    // --- [RUN]

    public IO<Shapes<Curve>> Run(Conditions conditions, Seq<Curve> curves)
        => (this, curves) switch {
            (Joined { PreserveDirection: var preserve, Simple: var simple, Gap: var gap }, _) =>
                Products.Many<Curve, int[]>(() => (Curve.JoinCurves(curves, gap.IfNone(conditions.Tolerances.Absolute), preserve, simple, out int[] key), key))
                    .Map(static joined => new Shapes<Curve>(joined.Values) {
                        Sources = joined.Values.Map((_, output) => toSeq(joined.Out).Map(static (target, input) => (Target: target, Input: input)).Filter(row => row.Target == output).Map(static row => row.Input).Strict()).Strict(),
                    }),
            (Sorted, _) =>
                from sorted in Products.Accepted(() => (Curve.SortCurves([.. curves], conditions.Tolerances.Absolute, out IList<IList<Curve.SortedSegment>> groups), groups))
                let order = toSeq(sorted.SelectMany(static group => group)).Strict()
                from directed in Products.Transfer(order.Map(segment =>
                    (from copy in Products.Acquired(Products.Of(curves[segment.CurveId].DuplicateCurve))
                     from turned in segment.Reversed? Products.Accepted(copy.Reverse) : IO.pure(unit)
                     select copy).BracketFail()))
                select new Shapes<Curve>(directed) { Sources = order.Map(static segment => Seq(segment.CurveId)).Strict() },
            (Outline, [_, ..]) =>
                (from copies in Products.Acquired(Products.Transfer(curves.Tail
                     .Scan((Curve: curves[0], Turned: false, End: curves[0].PointAtEnd), static (prior, next) =>
                         prior.End.DistanceTo(next.PointAtEnd) < prior.End.DistanceTo(next.PointAtStart) ? (next, true, next.PointAtStart) : (next, false, next.PointAtEnd))
                     .Map(static row =>
                         (from copy in Products.Acquired(Products.Of(row.Curve.DuplicateCurve))
                          from turned in row.Turned ? Products.Accepted(copy.Reverse) : IO.pure(unit)
                          select copy).BracketFail())))
                 from bridges in Products.Acquired(Products.Many<Curve>(() => copies.Zip(copies.Tail.Add(copies[0]))
                     .Filter(pair => pair.First.PointAtEnd.DistanceTo(pair.Second.PointAtStart) > conditions.Tolerances.Absolute)
                     .Map(static pair => new LineCurve(pair.First.PointAtEnd, pair.Second.PointAtStart)), required: false))
                 from joined in new Joined { PreserveDirection = true }.Run(conditions, copies + bridges)
                 select joined).Bracket(),
            (Tween { Count: var count, Match: var match }, [var first, var second]) => Products.Many(() => match switch {
    TweenMatch.ControlPoints => Curve.CreateTweenCurves(first, second, count, conditions.Tolerances.Absolute),
    TweenMatch.Refit => Curve.CreateTweenCurvesWithMatching(first, second, count, conditions.Tolerances.Absolute),
    TweenMatch.Sampled { Samples: var samples } => Curve.CreateTweenCurvesWithSampling(first, second, count, samples, conditions.Tolerances.Absolute),
}).Map(static tweens => new Shapes<Curve>(tweens)),
            (Mean, [var first, var second]) => Products.Of(() => Curve.CreateMeanCurve(first, second, conditions.Tolerances.Angle)).Map(static mean => new Shapes<Curve>(mean)),
            (FromViews { First: var along, Second: var across }, [var first, var second]) =>
                Products.Many(() => Curve.CreateCurve2View(first, second, along, across, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)).Map(static made => new Shapes<Curve>(made)),
            (Tween or Mean or FromViews, _) => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, curves.Count)),
            (Outline, _) => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Missing, curves.Count)),
            (Compatible { Points: var points, Accuracy: var accuracy }, _) => (points.IsSome, accuracy.IsSome) switch {
                (true, true) => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Unsupported, (nameof(Compatible.Points), nameof(Compatible.Accuracy)))),
                var (rebuilt, refitted) => Products.Many<Curve>(() => NurbsCurve.MakeCompatible(
                        curves, Point3d.Unset, Point3d.Unset, rebuilt ? 1 : refitted ? 2 : 0, points.IfNone(0), accuracy.IfNone(conditions.Tolerances.Absolute), conditions.Tolerances.Angle))
                    .Map(static made => new Shapes<Curve>(made)),
            },
        };
}

public closed record CurveDivision : IOperation<Curve, Shapes<Curve>> {

    // --- [CASES]

    public sealed record AtStations(Spacing Spacing) : CurveDivision;

    public sealed record ByPlane(Plane Plane) : CurveDivision;

    public sealed record BySurface(Surface Surface) : CurveDivision;

    public sealed record ByBrep(Brep Brep) : CurveDivision;

    public sealed record ByCurves(Seq<Curve> Curves) : CurveDivision;

    public sealed record Segments : CurveDivision;

    public sealed record Beziers : CurveDivision {
        public Option<double> CubicAccuracy { get; init; }
    }

    // --- [RUN]

    public IO<Shapes<Curve>> Run(Conditions conditions, Curve curve)
        => (this switch {
            AtStations { Spacing: var spacing } => IO.lift(spacing.On(conditions.Tolerances, curve)).Bind(stations => Products.Many(() => curve.Split(stations))),
            ByPlane { Plane: var plane } => Products.Many(() => curve.Split(plane, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            BySurface { Surface: var surface } => Products.Many(() => curve.Split(surface, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            ByBrep { Brep: var brep } => Products.Many(() => curve.Split(brep, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            ByCurves { Curves: var cutters } =>
                (from events in cutters.Map(cutter => Products.Acquired(Products.Of(() => Intersection.CurveCurve(curve, cutter, conditions.Tolerances.Absolute, conditions.Tolerances.Absolute)))
                         .Map(found => toSeq(found).Bind(static crossing => crossing.IsOverlap ? Seq(crossing.OverlapA.T0, crossing.OverlapA.T1) : Seq(crossing.ParameterA)).Strict()))
                     .Traverse(identity)
                     .As()
                 from pieces in Products.Many(() => curve.Split(toSeq(events.Bind(identity).Distinct().Order())))
                 select pieces).Bracket(),
            Segments => Products.Many(curve.DuplicateSegments),
            Beziers { CubicAccuracy: var accuracy } =>
                (from beziers in Products.Acquired(Products.Many(() => accuracy.Match(
                     Some: tolerance => BezierCurve.CreateCubicBeziers(curve, tolerance, conditions.Tolerances.Angle).Where(static bezier => bezier is not null),
                     None: () => BezierCurve.CreateBeziers(curve).AsEnumerable()), required: false))
                 from pieces in Products.Many<Curve>(() => beziers.Map(static bezier => bezier.ToNurbsCurve()))
                 select pieces).Bracket(),
        }).Map(static pieces => new Shapes<Curve>(pieces));
}
