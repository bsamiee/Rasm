using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CurveRebuild {
    public sealed record Points(int Count) : CurveRebuild;

    public sealed record Refit(double Accuracy) : CurveRebuild;

    internal static (SweepRebuild Mode, int Points, double Accuracy) Settings(Option<CurveRebuild> fit)
        => Applied(fit, static () => (SweepRebuild.None, 0, 0d), static count => (SweepRebuild.Rebuild, count, 0d), static accuracy => (SweepRebuild.Refit, 0, accuracy));

    internal static TResult Applied<TResult>(Option<CurveRebuild> fit, Func<TResult> original, Func<int, TResult> rebuild, Func<double, TResult> refit)
        => fit.Match(
            Some: held => held switch {
                Points points => rebuild(points.Count),
                Refit approximate => refit(approximate.Accuracy),
            },
            None: original);
}

public closed record CurveCombination : IOperation<Seq<Curve>, Shapes<Curve>> {
    public static CurveCombination Mean { get; } = new Plain(nameof(Mean), static (tolerances, curves) => curves is [var first, var second]
        ? Calls.Of(() => Curve.CreateMeanCurve(first, second, tolerances.Angle)).Map(static mean => new Shapes<Curve>(mean))
        : IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, curves.Count)));
    public static CurveCombination Sorted { get; } = new Plain(nameof(Sorted), static (tolerances, curves) =>
        from sorted in Calls.Accepted(() => (Curve.SortCurves([.. curves], tolerances.Absolute, out IList<IList<Curve.SortedSegment>> groups), groups))
        let order = toSeq(sorted.SelectMany(static segments => segments)).Strict()
        from directed in Scopes.Transfer(order.Map(segment => Directed(curves[segment.CurveId], segment.Reversed)))
        select new Shapes<Curve>(directed) { Sources = order.Map(static segment => Seq(segment.CurveId)).Strict() });

    private sealed record Plain(string Name, Func<Tolerances, Seq<Curve>, IO<Shapes<Curve>>> Combined) : CurveCombination {
        public override string ToString() => Name;
    }

    public sealed record Joined : CurveCombination {
        public bool PreserveDirection { get; init; }

        public bool Simple { get; init; }

        public Option<double> Gap { get; init; }
    }

    public sealed record Chained : CurveCombination {
        public Option<Point3d> From { get; init; }

        public Option<Point3d> To { get; init; }

        public bool Closed { get; init; }

        public bool PreserveDirection { get; init; }

        internal Seq<IO<Curve>> Steps(double tolerance, Seq<Curve> curves) {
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
    }

    public sealed record Tween(int Count) : CurveCombination {
        public bool Refit { get; init; }

        public Option<int> Samples { get; init; }
    }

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
            (Chained, []) => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Missing, nameof(curves))),
            (Chained chained, _) => Scopes.Transfer(IO.lift(() => chained.Steps(conditions.Tolerances.Absolute, curves)).Bind(static steps => Appended(steps)), chain =>
                when(chained.Closed, Calls.Accepted(() => chain.MakeClosed(conditions.Tolerances.Absolute))).As().Map(_ => new Shapes<Curve>(chain))),
            (Plain plain, _) => plain.Combined(conditions.Tolerances, curves),
            (Tween { Refit: true, Samples.IsSome: true }, _) => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Unsupported, this)),
            (Tween { Count: var count, Refit: var refit, Samples: var samples }, [var first, var second]) =>
                (from same in IO.lift(() => Curve.DoDirectionsMatch(first, second))
                 from aligned in same ? IO.pure(second) : Scopes.Acquired(Directed(second, reverse: true))
                 from tweens in Calls.Many(() => samples.Match(
                     Some: taken => Curve.CreateTweenCurvesWithSampling(first, aligned, count, taken, conditions.Tolerances.Absolute),
                     None: () => refit
                         ? Curve.CreateTweenCurvesWithMatching(first, aligned, count, conditions.Tolerances.Absolute)
                         : Curve.CreateTweenCurves(first, aligned, count, conditions.Tolerances.Absolute)))
                 select new Shapes<Curve>(tweens)).Bracket(),
            (FromViews { First: var along, Second: var across }, [var first, var second]) =>
                Calls.Many(() => Curve.CreateCurve2View(first, second, along, across, conditions.Tolerances.Absolute, conditions.Tolerances.Angle))
                    .Map(static made => new Shapes<Curve>(made)),
            (Tween or FromViews, _) => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, curves.Count)),
            (Compatible compatible, _) => Calls.Many<Curve>(() => {
                (SweepRebuild mode, int points, double accuracy) = CurveRebuild.Settings(compatible.Fit);
                return NurbsCurve.MakeCompatible(curves, Conversions.Unset(compatible.Start), Conversions.Unset(compatible.End), (int)mode, points,
                    mode is SweepRebuild.Refit ? accuracy : conditions.Tolerances.Absolute, conditions.Tolerances.Angle);
            }).Map(static made => new Shapes<Curve>(made)),
        });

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
