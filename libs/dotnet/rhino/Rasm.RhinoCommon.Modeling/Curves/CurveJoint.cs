using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CurvePick(Curve Curve, double Parameter) {
    public bool Reversed { get; init; }

    public CurveEnd Nearest => Curve.GetLength(new Interval(Curve.Domain.T0, Parameter)) <= Curve.GetLength(new Interval(Parameter, Curve.Domain.T1)) ? CurveEnd.Start : CurveEnd.End;

    internal CurveEnd End => (Nearest is CurveEnd.Start) != Reversed ? CurveEnd.Start : CurveEnd.End;

    internal Point3d Point => Curve.PointAt(Parameter);

    internal (Point3d Point, Vector3d Tangent) Outward => End is CurveEnd.Start ? (Curve.PointAtStart, -Curve.TangentAtStart) : (Curve.PointAtEnd, Curve.TangentAtEnd);
}

[SmartEnum]
public sealed partial class CornerTrim {
    public static readonly CornerTrim Joined = new(join: true, trim: true, finished: static (conditions, joining, sides, corners) =>
        joining.Run(conditions, toSeq(sides.Interleave(corners))).Bind(static joined => joined.Only).Map(static only => Seq(only)));
    public static readonly CornerTrim Trimmed = new(join: false, trim: true, finished: static (_, _, sides, corners) =>
        Calls.Many(() => sides.Interleave(corners).Select(static piece => piece.DuplicateCurve())));
    public static readonly CornerTrim Kept = new(join: false, trim: false, finished: static (_, _, _, corners) =>
        Calls.Many(() => corners.Map(static corner => corner.DuplicateCurve())));

    internal bool Join { get; }

    internal bool Trim { get; }

    [UseDelegateFromConstructor]
    private partial IO<Seq<Curve>> Finished(Conditions conditions, CurveCombination.Joined joining, Seq<Curve> sides, Seq<Curve> corners);

    internal IO<Seq<Curve>> Chamfer(Conditions conditions, CurveCombination.Joined joining, Seq<(Curve Curve, CurveEnd Entry)> sides)
        => Scopes.Acquired(Calls.Many<Curve>(() => sides.Zip(sides.Tail, static (before, after) =>
                new LineCurve(Tip(before.Curve, before.Entry is CurveEnd.Start ? CurveEnd.End : CurveEnd.Start), Tip(after.Curve, after.Entry)))))
            .Bind(corners => Finished(conditions, joining, sides.Map(static side => side.Curve), corners)).Bracket();

    internal static Point3d Tip(Curve curve, CurveEnd end) => end is CurveEnd.Start ? curve.PointAtStart : curve.PointAtEnd;
}

public closed record CurveJoint : IOperation<(CurvePick First, CurvePick Second), Shapes<Curve>> {

    // --- [CASES]

    public sealed record Blend(BlendContinuity First, BlendContinuity Second) : CurveJoint {
        public Option<(double First, double Second)> Bulges { get; init; }
    }

    public sealed record Match(BlendContinuity Continuity) : CurveJoint {
        public PreserveEnd OtherEnd { get; init; } = PreserveEnd.None;

        public bool Average { get; init; }
    }

    public sealed record Fillet(double Radius) : CurveJoint {
        public CornerTrim Trim { get; init; } = CornerTrim.Trimmed;

        public bool ArcExtension { get; init; } = true;
    }

    public sealed record Chamfer(double First, double Second) : CurveJoint {
        public CornerTrim Trim { get; init; } = CornerTrim.Trimmed;
    }

    public sealed record Arcs : CurveJoint {
        public double LengthRatio { get; init; } = 1d;
    }

    public sealed record ArcLineArc(double Radius) : CurveJoint;

    public sealed record Meet : CurveJoint;

    public sealed record TangentCircle : CurveJoint {
        public Option<CurvePick> Third { get; init; }
    }

    // --- [RUN]

    public IO<Shapes<Curve>> Run(Conditions conditions, (CurvePick First, CurvePick Second) subject) {
        IO<Seq<Curve>> Between(double value, Func<Point3d, Vector3d, Point3d, Vector3d, double, Curve> create) {
            (Point3d start, Vector3d incoming) = subject.First.Outward;
            (Point3d end, Vector3d outgoing) = subject.Second.Outward;
            return Calls.Many<Curve>(() => [create(start, incoming, end, -outgoing, value)]);
        }

        Seq<CurvePick> picks = this is TangentCircle tangent ? Seq(subject.First, subject.Second) + tangent.Third.ToSeq() : [subject.First, subject.Second];
        return Calls.OnGeometry(picks.Map(static GeometryBase (pick) => pick.Curve),
            IO.lift(() => Calls.Each(picks, static (pick, index) =>
                Fault.Unless(pick.Curve.Domain.IncludesParameter(pick.Parameter), RhinoReason.OutOfRange, pick.Parameter, index)))
            .Bind(_ => this switch {
                Blend { First: var first, Second: var second, Bulges.IsSome: true }
                    when first != second || first is not (BlendContinuity.Position or BlendContinuity.Tangency or BlendContinuity.Curvature) =>
                    IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.Unsupported, (first, second))),
                Blend { First: BlendContinuity.Position, Bulges.IsSome: true } => Calls.Many<Curve>(() => [new LineCurve(subject.First.Point, subject.Second.Point)]),
                Blend { First: var first, Second: var second, Bulges: var bulges } => bulges.Match(
                    Some: bulge =>
                        (from ending in Picked(subject.First, CurveEnd.End)
                         from starting in Picked(subject.Second, CurveEnd.Start)
                         from blend in Calls.Of(() => Curve.CreateBlendCurve(ending, starting, first, bulge.First, bulge.Second))
                         select Seq(blend)).Bracket(),
                    None: () => Calls.Many<Curve>(() => [Curve.CreateBlendCurve(
                        subject.First.Curve, subject.First.Parameter, subject.First.End is CurveEnd.Start, first,
                        subject.Second.Curve, subject.Second.Parameter, subject.Second.End is CurveEnd.End, second)])),
                Match { Continuity: var continuity, OtherEnd: var preserve, Average: var average } => Calls.Many(() => Curve.CreateMatchCurve(
                    subject.First.Curve, subject.First.End is CurveEnd.Start, continuity, subject.Second.Curve, subject.Second.End is CurveEnd.End, preserve, average)),
                Fillet { Radius: var radius, Trim: var trim, ArcExtension: var extension } => Calls.Many(() => Curve.CreateFilletCurves(
                    subject.First.Curve, subject.First.Point, subject.Second.Curve, subject.Second.Point,
                        radius, trim.Join, trim.Trim, extension, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
                Chamfer chamfer when chamfer.First is not (> 0d and < double.PositiveInfinity) || chamfer.Second is not (> 0d and < double.PositiveInfinity) =>
                    IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.OutOfRange, chamfer)),
                Chamfer { First: var first, Second: var second, Trim: var trim } =>
                    (from trimmed in Scopes.Acquired(new Fillet(0d).Run(conditions, subject))
                     from pair in trimmed.Values switch {
                         [var ending, var starting] => IO.pure((Ending: ending, Starting: starting)),
                         _ => IO.fail<(Curve Ending, Curve Starting)>(Fault.Of(RhinoReason.Mismatched, trimmed.Values.Count)),
                     }
                     let ends = (from left in Seq(CurveEnd.Start, CurveEnd.End)
                                 from right in Seq(CurveEnd.Start, CurveEnd.End)
                                 select (Ending: left, Starting: right))
                         .MinBy(row => CornerTrim.Tip(pair.Ending, row.Ending).DistanceTo(CornerTrim.Tip(pair.Starting, row.Starting)))
                     from ending in Scopes.Acquired(Calls.Of(() => pair.Ending.Trim(ends.Ending, first)))
                     from starting in Scopes.Acquired(Calls.Of(() => pair.Starting.Trim(ends.Starting, second)))
                     from made in trim.Chamfer(conditions, new(),
                         [(ending, ends.Ending is CurveEnd.Start ? CurveEnd.End : CurveEnd.Start), (starting, ends.Starting)])
                     select made).Bracket(),
                Arcs arcs => Between(arcs.LengthRatio, Curve.CreateArcBlend),
                ArcLineArc blend => Between(blend.Radius, Curve.CreateArcLineArcBlend),
                Meet =>
                    (from first in Scopes.Acquired(Calls.Of(subject.First.Curve.DuplicateCurve))
                     from second in Scopes.Acquired(Calls.Of(subject.Second.Curve.DuplicateCurve))
                     from met in Calls.Accepted(() => Curve.MakeEndsMeet(first, subject.First.End is CurveEnd.Start, second, subject.Second.End is CurveEnd.Start))
                     select Seq(first, second)).BracketFail(),
                TangentCircle { Third: var third } =>
                    from circle in IO.lift(() => third.Match(
                        Some: pick
                            => Circle.TryFitCircleTTT(subject.First.Curve, subject.Second.Curve, pick.Curve, subject.First.Parameter, subject.Second.Parameter, pick.Parameter),
                        None: () => Circle.TryFitCircleTT(subject.First.Curve, subject.Second.Curve, subject.First.Parameter, subject.Second.Parameter)))
                    from valid in IO.lift(Fault.Unless(circle.IsValid, RhinoReason.Declined, circle))
                    from arc in Calls.Many<Curve>(() => [new ArcCurve(circle)])
                    select arc,
            }).Map(static curves => new Shapes<Curve>(curves)));
    }

    private static IO<Curve> Picked(CurvePick pick, CurveEnd at)
        => from end in IO.lift(() => pick.End)
           let span = end is CurveEnd.Start ? new Interval(pick.Parameter, pick.Curve.Domain.T1) : new Interval(pick.Curve.Domain.T0, pick.Parameter)
           from piece in Scopes.Acquired(Calls.Of(() => pick.Curve.Trim(span)))
           from directed in when(end != at, Calls.Accepted(piece.Reverse)).As()
           select piece;
}
