using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CurvePick(Curve Curve, GeometryAddress At) {
    public bool Reversed { get; init; }
}

public closed record CurveConnection : IOperation<(CurvePick First, CurvePick Second), Shapes<Curve>> {
    public static CurveConnection Meet { get; } = new Plain();

    private sealed record Plain : CurveConnection { public override string ToString() => nameof(Meet); }

    private sealed record Side(Curve Curve, double Parameter, CurveEnd End) {
        internal Point3d Point => Curve.PointAt(Parameter);

        internal (Point3d Point, Vector3d Tangent) Outward => End is CurveEnd.Start ? (Curve.PointAtStart, -Curve.TangentAtStart) : (Curve.PointAtEnd, Curve.TangentAtEnd);

        internal static Fin<Side> Of(CurvePick pick, int index)
            => pick.Curve.Parameter(pick.At).MapFail(error => error.Indexed(index)).Map(t => {
                bool early = pick.Curve.GetLength(new Interval(pick.Curve.Domain.T0, t)) <= pick.Curve.GetLength(new Interval(t, pick.Curve.Domain.T1));
                return new Side(pick.Curve, t, early != pick.Reversed ? CurveEnd.Start : CurveEnd.End);
            });

        internal IO<Curve> Towards(CurveEnd at)
            => from piece in Scopes.Acquired(Calls.Of(() => Curve.Trim(End is CurveEnd.Start ? new Interval(Parameter, Curve.Domain.T1) : new Interval(Curve.Domain.T0, Parameter))))
               from directed in when(End != at, Calls.Accepted(piece.Reverse)).As()
               select piece;
    }

    public sealed record Blend(BlendContinuity First, BlendContinuity Second) : CurveConnection {
        public Option<(double First, double Second)> Bulges { get; init; }
    }

    public sealed record Match(BlendContinuity Continuity) : CurveConnection {
        public PreserveEnd OtherEnd { get; init; } = PreserveEnd.None;

        public bool Average { get; init; }
    }

    public sealed record Fillet(double Radius) : CurveConnection {
        public bool Join { get; init; }

        public bool Trim { get; init; } = true;

        public bool ArcExtension { get; init; } = true;
    }

    public sealed record Chamfer(double First, double Second) : CurveConnection {
        public bool Join { get; init; }

        public bool Trim { get; init; } = true;
    }

    public sealed record Arcs : CurveConnection {
        public double LengthRatio { get; init; } = 1d;
    }

    public sealed record ArcLineArc(double Radius) : CurveConnection;

    public sealed record TangentCircle : CurveConnection {
        public Option<CurvePick> Third { get; init; }
    }

    public IO<Shapes<Curve>> Run(Conditions conditions, (CurvePick First, CurvePick Second) subject) {
        Seq<CurvePick> picks = this is TangentCircle tangent ? Seq(subject.First, subject.Second) + tangent.Third.ToSeq() : [subject.First, subject.Second];
        return Calls.OnGeometry(picks.Map(static GeometryBase (pick) => pick.Curve), IO.lift(() => Calls.Each(picks, Side.Of)).Bind(sides => Connected(conditions, sides)))
            .Map(static curves => new Shapes<Curve>(curves));
    }

    private IO<Seq<Curve>> Connected(Conditions conditions, Seq<Side> sides) {
        (Tolerances tolerances, Side first, Side second) = (conditions.Tolerances, sides[0], sides[1]);
        return this switch {
            Blend { First: var leaving, Second: var arriving, Bulges.IsSome: true }
                when leaving != arriving || leaving is not (BlendContinuity.Position or BlendContinuity.Tangency or BlendContinuity.Curvature) =>
                IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.Unsupported, (leaving, arriving))),
            Blend { First: BlendContinuity.Position, Bulges.IsSome: true } => Calls.Many<Curve>(() => [new LineCurve(first.Point, second.Point)]),
            Blend { First: var leaving, Second: var arriving, Bulges: var bulges } => bulges.Match(
                Some: bulge =>
                    (from ending in first.Towards(CurveEnd.End)
                     from starting in second.Towards(CurveEnd.Start)
                     from blend in Calls.Of(() => Curve.CreateBlendCurve(ending, starting, leaving, bulge.First, bulge.Second))
                     select Seq(blend)).Bracket(),
                None: () => Calls.Many<Curve>(() => [Curve.CreateBlendCurve(
                    first.Curve, first.Parameter, first.End is CurveEnd.Start, leaving, second.Curve, second.Parameter, second.End is CurveEnd.End, arriving)])),
            Match { Continuity: var continuity, OtherEnd: var preserve, Average: var average } => Calls.Many(() => Curve.CreateMatchCurve(
                first.Curve, first.End is CurveEnd.Start, continuity, second.Curve, second.End is CurveEnd.End, preserve, average)),
            Fillet { Radius: var radius, Join: var joined, Trim: var trim, ArcExtension: var extension } => Rounded(tolerances, first, second, radius, joined, trim, extension),
            Chamfer chamfer when chamfer.First is not (> 0d and < double.PositiveInfinity) || chamfer.Second is not (> 0d and < double.PositiveInfinity) =>
                IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.OutOfRange, chamfer)),
            Chamfer chamfer => Beveled(conditions, first, second, chamfer),
            Arcs { LengthRatio: var ratio } => Bridged(first.Outward, second.Outward, ratio, Curve.CreateArcBlend),
            ArcLineArc { Radius: var radius } => Bridged(first.Outward, second.Outward, radius, Curve.CreateArcLineArcBlend),
            Plain =>
                (from ending in Scopes.Acquired(Calls.Of(first.Curve.DuplicateCurve))
                 from starting in Scopes.Acquired(Calls.Of(second.Curve.DuplicateCurve))
                 from met in Calls.Accepted(() => Curve.MakeEndsMeet(ending, first.End is CurveEnd.Start, starting, second.End is CurveEnd.Start))
                 select Seq(ending, starting)).BracketFail(),
            TangentCircle =>
                from circle in IO.lift(() => sides is [_, _, var third]
                    ? Circle.TryFitCircleTTT(first.Curve, second.Curve, third.Curve, first.Parameter, second.Parameter, third.Parameter)
                    : Circle.TryFitCircleTT(first.Curve, second.Curve, first.Parameter, second.Parameter))
                from valid in IO.lift(Fault.Unless(circle.IsValid, RhinoReason.Declined, circle))
                from arc in Calls.Many<Curve>(() => [new ArcCurve(circle)])
                select arc,
        };
    }

    private static IO<Seq<Curve>> Rounded(Tolerances tolerances, Side first, Side second, double radius, bool joined = false, bool trim = true, bool extension = true)
        => Calls.Many(() => Curve.CreateFilletCurves(first.Curve, first.Point, second.Curve, second.Point,
            radius, joined, trim || joined, extension, tolerances.Absolute, tolerances.Angle));

    private static IO<Seq<Curve>> Beveled(Conditions conditions, Side first, Side second, Chamfer chamfer) {
        return (from sharp in Scopes.Acquired(Rounded(conditions.Tolerances, first, second, radius: 0d))
                from pair in sharp switch {
                    [var ending, var starting] => IO.pure((Ending: ending, Starting: starting)),
                    _ => IO.fail<(Curve Ending, Curve Starting)>(Fault.Of(RhinoReason.Mismatched, sharp.Count)),
                }
                let corner = (from left in Seq(CurveEnd.Start, CurveEnd.End)
                              from right in Seq(CurveEnd.Start, CurveEnd.End)
                              select (Ending: left, Starting: right))
                    .MinBy(row => Tip(pair.Ending, row.Ending).DistanceTo(Tip(pair.Starting, row.Starting)))
                from ending in Scopes.Acquired(Calls.Of(() => pair.Ending.Trim(corner.Ending, chamfer.First)))
                from starting in Scopes.Acquired(Calls.Of(() => pair.Starting.Trim(corner.Starting, chamfer.Second)))
                let bevel = Calls.Of<Curve>(() => new LineCurve(Tip(ending, corner.Ending), Tip(starting, corner.Starting)))
                from made in chamfer switch {
                    { Join: true } => new CurveCombination.Chained { From = Tip(ending, corner.Ending is CurveEnd.Start ? CurveEnd.End : CurveEnd.Start) }
                        .Single(conditions, [ending, starting]).Map(static only => Seq(only)),
                    { Trim: true } => Scopes.Transfer(Seq(Calls.Of(ending.DuplicateCurve), bevel, Calls.Of(starting.DuplicateCurve))),
                    _ => bevel.Map(static only => Seq(only)),
                }
                select made).Bracket();

        static Point3d Tip(Curve curve, CurveEnd end) => end is CurveEnd.Start ? curve.PointAtStart : curve.PointAtEnd;
    }

    private static IO<Seq<Curve>> Bridged((Point3d Point, Vector3d Tangent) leaving, (Point3d Point, Vector3d Tangent) arriving, double value,
        Func<Point3d, Vector3d, Point3d, Vector3d, double, Curve> create, [CallerArgumentExpression(nameof(create))] string expression = "")
        => Calls.Many<Curve>(() => [create(leaving.Point, leaving.Tangent, arriving.Point, -arriving.Tangent, value)], expression: expression);
}
