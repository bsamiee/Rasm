using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;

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
        public CurveRebuild Fit { get; init; } = new CurveRebuild.AsIs();

        public Option<Point3d> Start { get; init; }

        public Option<Point3d> End { get; init; }
    }

    public sealed record FromViews(Vector3d First, Vector3d Second) : CurveCombination;

    // --- [RUN]

    public IO<Shapes<Curve>> Run(Conditions conditions, Seq<Curve> curves)
        => Calls.OnGeometry(curves.Map(static GeometryBase (curve) => curve), (this, curves) switch {
            (Joined { PreserveDirection: var preserve, Simple: var simple, Gap: var gap }, _) =>
                Calls.Many(() => (Curve.JoinCurves(curves, gap.IfNone(conditions.Tolerances.Absolute), preserve, simple, out int[] key), key), minimum: curves.IsEmpty ? 0 : 1)
                    .Map(static joined => {
                        ILookup<int, int> inputs = joined.Out.Index().ToLookup(static row => row.Item, static row => row.Index);
                        return new Shapes<Curve>(joined.Values) { Sources = joined.Values.Map((_, output) => toSeq(inputs[output]).Strict()).Strict() };
                    }),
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
            (Compatible fit, _) => Calls.Many<Curve>(() => {
                (int method, int points, double accuracy) = fit.Fit switch {
                    CurveRebuild.AsIs => (0, 0, conditions.Tolerances.Absolute),
                    CurveRebuild.Points { Count: var count } => (1, count, conditions.Tolerances.Absolute),
                    CurveRebuild.Refit { Accuracy: var tolerance } => (2, 0, tolerance),
                };
                return NurbsCurve.MakeCompatible(
                    curves, Conversions.Unset(fit.Start), Conversions.Unset(fit.End), method, points, accuracy, conditions.Tolerances.Angle);
            })
                .Map(static made => new Shapes<Curve>(made)),
        });

    private static IO<Curve> Directed(Curve curve, bool reverse) => Scopes.Transfer(Calls.Of(curve.DuplicateCurve), copy => when(reverse, Calls.Accepted(copy.Reverse)).As().Map(_ => copy));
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
        => Calls.OnGeometry(this switch {
            BySurface surface => [curve, surface.Surface],
            ByBrep brep => [curve, brep.Brep],
            ByCurves cutters => curve.Cons(cutters.Curves).Map(static GeometryBase (held) => held),
            AtStations or ByPlane or Segments or Beziers => [curve],
        }, (this switch {
            AtStations { Spacing: var spacing } => IO.lift(() => spacing.On(conditions.Tolerances, curve)).Bind(stations => Calls.Many(() => curve.Split(stations))),
            ByPlane { Plane: var plane } => Calls.Many(() => curve.Split(plane, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            BySurface { Surface: var surface } => Calls.Many(() => curve.Split(surface, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            ByBrep { Brep: var brep } => Calls.Many(() => curve.Split(brep, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            ByCurves { Curves: var cutters } =>
                from crossed in Calls.Each(cutters.Map(cutter => new CurveCrossing.WithCurve(cutter).Run(conditions, curve)))
                let stations = crossed.Bind(static events => events.Events).Bind(static found => found switch {
                    CurveEvent.Touch touch => Seq(touch.Parameter),
                    CurveEvent.Overlap overlap => Seq(overlap.Domain.T0, overlap.Domain.T1),
                })
                from pieces in Calls.Many(() => curve.Split(stations))
                select pieces,
            Segments => Calls.Many(curve.DuplicateSegments),
            Beziers { CubicAccuracy: var accuracy } =>
                Scopes.Acquired(Calls.Many(() => accuracy.Match(
                        Some: tolerance => BezierCurve.CreateCubicBeziers(curve, tolerance, conditions.Tolerances.Angle),
                        None: () => BezierCurve.CreateBeziers(curve))))
                    .Bind(beziers => Calls.Many<Curve>(() => beziers.Map(static bezier => bezier.ToNurbsCurve())))
                    .Bracket(),
        }).Map(static pieces => new Shapes<Curve>(pieces)));
}
