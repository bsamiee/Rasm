using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CurvePick(Curve Curve, double Parameter) {
    public bool Reversed { get; init; }

    public CurveEnd Nearest
        => Curve.GetLength(new Interval(Curve.Domain.T0, Parameter)) <= Curve.GetLength(new Interval(Parameter, Curve.Domain.T1)) ? CurveEnd.Start : CurveEnd.End;

    internal CurveEnd End => (Nearest is CurveEnd.Start) != Reversed ? CurveEnd.Start : CurveEnd.End;

    internal Point3d Point => Curve.PointAt(Parameter);

    internal IO<Curve> Toward(CurveEnd end)
        => (from copy in Products.Acquired(Products.Of(Curve.DuplicateCurve))
            from turned in End != end ? Products.Accepted(copy.Reverse) : IO.pure(unit)
            select copy).BracketFail();
}

[SmartEnum]
public sealed partial class CornerTrim {
    public static readonly CornerTrim Joined = new(join: true, trim: true, finished: static (conditions, ending, corner, starting) =>
        new CurveCombination.Joined().Run(conditions, Seq(ending, corner, starting)).Bind(static joined => joined.Only).Map(static only => Seq(only)));
    public static readonly CornerTrim Trimmed = new(join: false, trim: true, finished: static (_, ending, corner, starting) =>
        Products.Many(() => Seq(ending, corner, starting).Map(static piece => piece.DuplicateCurve())));
    public static readonly CornerTrim Kept = new(join: false, trim: false, finished: static (_, _, corner, _) => Products.Many(() => Seq(corner.DuplicateCurve())));

    internal bool Join { get; }

    internal bool Trim { get; }

    [UseDelegateFromConstructor]
    internal partial IO<Seq<Curve>> Finished(Conditions conditions, Curve ending, Curve corner, Curve starting);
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

    public IO<Shapes<Curve>> Run(Conditions conditions, (CurvePick First, CurvePick Second) subject)
        => (this switch {
            Blend { First: var first, Second: var second, Bulges.IsSome: true } when first != second => IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.Unsupported, (first, second))),
            Blend { First: var first, Second: var second, Bulges: var bulges } => bulges.Match(
                Some: bulge => Joined(subject, (ending, starting) => Products.Many<Curve>(() => [Curve.CreateBlendCurve(ending, starting, first, bulge.First, bulge.Second)])),
                None: () => Products.Many<Curve>(() => [Curve.CreateBlendCurve(
                    subject.First.Curve, subject.First.Parameter, subject.First.End is CurveEnd.Start, first,
                    subject.Second.Curve, subject.Second.Parameter, subject.Second.End is CurveEnd.End, second)])),
            Match { Continuity: var continuity, OtherEnd: var preserve, Average: var average } => Products.Many(() => Curve.CreateMatchCurve(
                subject.First.Curve, subject.First.End is CurveEnd.Start, continuity, subject.Second.Curve, subject.Second.End is CurveEnd.End, preserve, average)),
            Fillet { Radius: var radius, Trim: var trim, ArcExtension: var extension } => Products.Many(() => Curve.CreateFilletCurves(
                subject.First.Curve, subject.First.Point, subject.Second.Curve, subject.Second.Point, radius, trim.Join, trim.Trim, extension, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
            Chamfer { First: var first, Second: var second, Trim: var trim } =>
                (from trimmed in Products.Acquired(Products.Many(() => Curve.CreateFilletCurves(
                     subject.First.Curve, subject.First.Point, subject.Second.Curve, subject.Second.Point, 0d, @join: false, trim: true, arcExtension: true, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)))
                 from pair in trimmed switch {
                     [var ending, var starting] => IO.pure((Ending: ending, Starting: starting)),
                     _ => IO.fail<(Curve Ending, Curve Starting)>(Fault.Of(RhinoReason.Mismatched, trimmed.Count)),
                 }
                 let ends = toSeq(
                         from endingEnd in Seq(CurveEnd.Start, CurveEnd.End)
                         from startingEnd in Seq(CurveEnd.Start, CurveEnd.End)
                         select (Ending: endingEnd, Starting: startingEnd))
                     .OrderBy(row => Tip(pair.Ending, row.Ending).DistanceTo(Tip(pair.Starting, row.Starting)))
                     .First()
                 from ending in Products.Acquired(Products.Of(() => pair.Ending.Trim(ends.Ending, first)))
                 from starting in Products.Acquired(Products.Of(() => pair.Starting.Trim(ends.Starting, second)))
                 from line in Products.Acquired(Products.Of<Curve>(() => new LineCurve(Tip(ending, ends.Ending), Tip(starting, ends.Starting))))
                 from made in trim.Finished(conditions, ending, line, starting)
                 select made).Bracket(),
            Arcs { LengthRatio: var ratio }
    => Joined(subject, (ending, starting) =>
                Products.Many(() => Seq(Curve.CreateArcBlend(ending.PointAtEnd, ending.TangentAtEnd, starting.PointAtStart, starting.TangentAtStart, ratio)))),
            ArcLineArc { Radius: var radius }
    => Joined(subject, (ending, starting) =>
                Products.Many(() => Seq(Curve.CreateArcLineArcBlend(ending.PointAtEnd, ending.TangentAtEnd, starting.PointAtStart, starting.TangentAtStart, radius)))),
            Meet =>
                (from first in Products.Acquired(Products.Of(subject.First.Curve.DuplicateCurve))
                 from second in Products.Acquired(Products.Of(subject.Second.Curve.DuplicateCurve))
                 from met in Products.Accepted(() => Curve.MakeEndsMeet(first, subject.First.End is CurveEnd.Start, second, subject.Second.End is CurveEnd.Start))
                 select Seq(first, second)).BracketFail(),
            TangentCircle { Third: var third }
    =>
                from circle in IO.lift(() => third.Match(
                    Some: pick => Circle.TryFitCircleTTT(subject.First.Curve, subject.Second.Curve, pick.Curve, subject.First.Parameter, subject.Second.Parameter, pick.Parameter),
                    None: () => Circle.TryFitCircleTT(subject.First.Curve, subject.Second.Curve, subject.First.Parameter, subject.Second.Parameter)))
                from valid in IO.lift(Fault.Unless(circle.IsValid, RhinoReason.Declined, circle))
                from arc in Products.Many<Curve>(() => [new ArcCurve(circle)])
                select arc,
        }).Map(static curves => new Shapes<Curve>(curves));

    private static IO<Seq<Curve>> Joined((CurvePick First, CurvePick Second) subject, Func<Curve, Curve, IO<Seq<Curve>>> blend)
        => (from ending in Products.Acquired(subject.First.Toward(CurveEnd.End))
            from starting in Products.Acquired(subject.Second.Toward(CurveEnd.Start))
            from made in blend(ending, starting)
            select made).Bracket();

    private static Point3d Tip(Curve curve, CurveEnd end) => end is CurveEnd.Start ? curve.PointAtStart : curve.PointAtEnd;
}
