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
        public Option<int> Points { get; init; }

        public Option<double> Accuracy { get; init; }

        public Option<Point3d> Start { get; init; }

        public Option<Point3d> End { get; init; }
    }

    public sealed record FromViews(Vector3d First, Vector3d Second) : CurveCombination;

    // --- [RUN]

    public IO<Shapes<Curve>> Run(Conditions conditions, Seq<Curve> curves)
        => Products.OnGeometry(curves.Map(static GeometryBase (curve) => curve), (this, curves) switch {
            (Joined { PreserveDirection: var preserve, Simple: var simple, Gap: var gap }, _) =>
                Products.Many(() => (Curve.JoinCurves(curves, gap.IfNone(conditions.Tolerances.Absolute), preserve, simple, out int[] key), key), minimum: curves.IsEmpty ? 0 : 1)
                    .Map(static joined => {
                        ILookup<int, int> inputs = Enumerable.Index(joined.Out).ToLookup(static row => row.Item, static row => row.Index);
                        return new Shapes<Curve>(joined.Values) { Sources = joined.Values.Map((_, output) => toSeq(inputs[output]).Strict()).Strict() };
                    }),
            (Sorted, _) =>
                from sorted in Products.Accepted(() => (Curve.SortCurves([.. curves], conditions.Tolerances.Absolute, out IList<IList<Curve.SortedSegment>> groups), groups))
                let order = toSeq(sorted.SelectMany(static segments => segments)).Strict()
                from directed in Products.Transfer(order.Map(segment => Directed(curves[segment.CurveId], segment.Reversed ? CurveEnd.End : CurveEnd.Start)))
                select new Shapes<Curve>(directed) { Sources = order.Map(static segment => Seq(segment.CurveId)).Strict() },
            (Outline, [_, ..]) =>
                (from initial in IO.lift(() => curves[0].PointAtEnd)
                 let order = curves.Tail.Scan((Curve: curves[0], Start: CurveEnd.Start, End: initial), static (prior, next) => {
                     (Point3d start, Point3d end) = (next.PointAtStart, next.PointAtEnd);
                     return prior.End.DistanceTo(end) < prior.End.DistanceTo(start) ? (next, CurveEnd.End, start) : (next, CurveEnd.Start, end);
                 })
                 from copies in Products.Acquired(Products.Transfer(order.Map(static row => Directed(row.Curve, row.Start))))
                 let gaps = copies.Zip(copies.Tail.Add(copies[0]), static (before, after) => new Line(before.PointAtEnd, after.PointAtStart))
                 from bridges in Products.Acquired(Products.Many<Curve>(() => gaps.Filter(line => line.Length > conditions.Tolerances.Absolute)
                     .Map(static line => new LineCurve(line)), minimum: 0))
                 from joined in new Joined { PreserveDirection = true }.Run(conditions, copies + bridges)
                 select joined with { Sources = joined.Sources.Map(inputs => inputs.Filter(index => index < curves.Count).Strict()).Strict() }).Bracket(),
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
            (Compatible { Points.IsSome: true, Accuracy.IsSome: true }, _) =>
                IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Unsupported, (nameof(Compatible.Points), nameof(Compatible.Accuracy)))),
            (Compatible { Points: var points, Accuracy: var accuracy } fit, _) => Products.Many<Curve>(() => NurbsCurve.MakeCompatible(
                    curves, Conversions.Unset(fit.Start), Conversions.Unset(fit.End), (points.IsSome, accuracy.IsSome) switch { (true, _) => 1, (_, true) => 2, _ => 0 },
                    points.IfNone(0), accuracy.IfNone(conditions.Tolerances.Absolute), conditions.Tolerances.Angle))
                .Map(static made => new Shapes<Curve>(made)),
        });

    internal static IO<Curve> Directed(Curve curve, CurveEnd start)
        => Products.Transfer(Products.Of(curve.DuplicateCurve), copy => when(start is CurveEnd.End, Products.Accepted(copy.Reverse)).As().Map(_ => copy));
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
        => Products.OnGeometry(this switch {
            BySurface surface => [curve, surface.Surface],
            ByBrep brep => [curve, brep.Brep],
            ByCurves cutters => curve.Cons(cutters.Curves).Map(static GeometryBase (held) => held),
            AtStations or ByPlane or Segments or Beziers => [curve],
        }, (this switch {
            AtStations { Spacing: var spacing } => IO.lift(() => spacing.On(conditions.Tolerances, curve)).Bind(stations => Products.Many(() => curve.Split(stations))),
            ByPlane { Plane: var plane } => Products.Many(() => curve.Split(plane, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            BySurface { Surface: var surface } => Products.Many(() => curve.Split(surface, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            ByBrep { Brep: var brep } => Products.Many(() => curve.Split(brep, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            ByCurves { Curves: var cutters } =>
                from crossed in Products.Each(cutters.Map(cutter => new CurveCrossing.WithCurve(cutter).Run(conditions, curve)))
                let stations = crossed.Bind(static events => events.Events).Bind(static found => found switch {
                    CurveEvent.Touch touch => Seq(touch.Parameter),
                    CurveEvent.Overlap overlap => Seq(overlap.Domain.T0, overlap.Domain.T1),
                })
                from pieces in Products.Many(() => curve.Split(stations))
                select pieces,
            Segments => Products.Many(curve.DuplicateSegments),
            Beziers { CubicAccuracy: var accuracy } =>
                Products.Acquired(Products.Many(() => accuracy.Match(
                        Some: tolerance => BezierCurve.CreateCubicBeziers(curve, tolerance, conditions.Tolerances.Angle),
                        None: () => BezierCurve.CreateBeziers(curve))))
                    .Bind(beziers => Products.Many<Curve>(() => beziers.Map(static bezier => bezier.ToNurbsCurve())))
                    .Bracket(),
        }).Map(static pieces => new Shapes<Curve>(pieces)));
}
