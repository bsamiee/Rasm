using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino.Geometry.Collections;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union KnotSelection(double, Interval, (int Minimum, int Maximum, double Tolerance));

public closed record KnotChange {
    public sealed record Degree([property: Range(1, MaximumDegree)] int Value) : KnotChange;

    public sealed record Insert(Seq<double> At) : KnotChange {
        public int Multiplicity { get; init; } = 1;
    }

    public sealed record Remove(KnotSelection Selection) : KnotChange;

    public sealed record Uniform : KnotChange;
    public sealed record Bezier(bool UnitEndWeights = false) : KnotChange;

    public sealed record Like(NurbsCurve Template) : KnotChange {
        public Option<double> EndDistance { get; init; }
        public Option<double> InteriorDistance { get; init; }
        public Option<double> Accuracy { get; init; }
        public int Refinements { get; init; }
    }

    public sealed record Clamp(CurveEnd End) : KnotChange;
    public sealed record Spaced(double Step, bool Periodic = false) : KnotChange;
    public sealed record Rational(bool Value) : KnotChange;

    internal const int MaximumDegree = 11;

    // --- [BASIS]

    private static Interval PointCounts(int degree, int limit) => new(degree + 1d, limit);

    internal static Scale PointScale(int degree, int limit = int.MaxValue) {
        Interval counts = PointCounts(degree, limit);
        return Scale.Count.Within(counts.T0, counts.T1);
    }

    internal static bool Fits(int degree, int points, int limit = int.MaxValue) => degree is >= 1 and <= MaximumDegree && PointCounts(degree, limit).IncludesParameter(points);

    private static IO<Unit> Removed(Interval span, IEnumerable<double> knots, Func<int, int, bool> remove, [CallerArgumentExpression(nameof(remove))] string expression = "")
        => IO.lift(() => toSeq(knots).Map((knot, index) => span.IncludesParameter(knot) ? Some(index) : None).Somes().Strict())
            .Bind(inside => inside.IsEmpty ? IO.fail<Unit>(Fault.Of(RhinoReason.OutOfRange, span)) : Calls.Accepted(() => remove(inside[0], inside[^1] + 1), expression));

    // --- [CURVES]

    internal IO<Curve> Applied(Tolerances tolerances, Curve curve) {
        IO<Curve> Changed(Func<NurbsCurve, bool> change, [CallerArgumentExpression(nameof(change))] string expression = "")
            => curve.Nurbs.Bind(nurbs => Calls.Accepted(() => (change(nurbs), (Curve)nurbs), expression)).BracketFail();

        return this switch {
            Like like => Calls.OnGeometry([like.Template], Calls.Of<Curve>(() => like.Template.MatchToCurve(
                curve, like.EndDistance.IfNone(tolerances.Absolute), like.InteriorDistance.IfNone(tolerances.Absolute), like.Accuracy.IfNone(tolerances.Absolute), like.Refinements))),
            Remove { Selection: double nearest } => Changed(nurbs => nurbs.Knots.RemoveKnotAt(nearest)),
            Remove { Selection: Interval span } => curve.Nurbs.Bind(nurbs => Removed(span, nurbs.Knots, nurbs.Knots.RemoveKnots).Map(Curve (_) => nurbs)).BracketFail(),
            Remove { Selection: ValueTuple<int, int, double>(var minimum, var maximum, var tolerance) } =>
                Changed(nurbs => nurbs.Knots.RemoveMultipleKnots(minimum, maximum, tolerance) > 0),
            Remove { Selection: null } => IO.fail<Curve>(Fault.Of(RhinoReason.Missing, nameof(KnotSelection))),
            Degree degree => Changed(nurbs => nurbs.IncreaseDegree(degree.Value)),
            Insert insert => Changed(nurbs => insert.At.ForAll(at => nurbs.Knots.InsertKnot(at, insert.Multiplicity))),
            Uniform => Changed(static nurbs => nurbs.MakeUniform()),
            Bezier bezier => Changed(nurbs => nurbs.MakePiecewiseBezier(bezier.UnitEndWeights)),
            Clamp clamp => Changed(nurbs => nurbs.Knots.ClampEnd(clamp.End)),
            Spaced spacing => Changed(nurbs => spacing.Periodic ? nurbs.Knots.CreatePeriodicKnots(spacing.Step) : nurbs.Knots.CreateUniformKnots(spacing.Step)),
            Rational rational => Changed(nurbs => rational.Value ? nurbs.Points.MakeRational() : nurbs.Points.MakeNonRational()),
        };
    }

    // --- [SURFACES]

    internal IO<Unit> Applied(NurbsSurface surface, SurfaceDirection direction) {
        NurbsSurfaceKnotList knots = direction.Knots(surface);
        return this switch {
            Remove { Selection: Interval span } => Removed(span, knots, knots.RemoveKnots),
            Degree degree => Calls.Accepted(() => direction.IncreaseDegree(surface, degree.Value)),
            Insert insert => Calls.Accepted(() => insert.At.ForAll(at => knots.InsertKnot(at, insert.Multiplicity))),
            Uniform => Calls.Accepted(() => surface.MakeUniform(direction.Index)),
            Clamp clamp => Calls.Accepted(() => knots.ClampEnd(clamp.End)),
            Remove { Selection: double parameter } =>
                from at in IO.lift(Conversions.Within(surface.Domain(direction.Index), parameter))
                let degree = surface.Degree(direction.Index)
                let interior = knots.Count - 2 * degree
                from present in IO.lift(Fault.Unless(interior > 0, RhinoReason.Declined, at))
                let nearest = Enumerable.Range(degree, interior).MinBy(index => double.Abs(knots[index] - at))
                from removed in Calls.Accepted(() => knots.RemoveKnots(nearest, nearest + 1))
                select removed,
            Remove { Selection: ValueTuple<int, int, double>(var minimum, var maximum, var tolerance) } =>
                Calls.Accepted(() => knots.RemoveMultipleKnots(minimum, maximum, tolerance) > 0),
            Remove { Selection: null } => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, nameof(KnotSelection))),
            Spaced spacing => Calls.Accepted(() => spacing.Periodic ? knots.CreatePeriodicKnots(spacing.Step) : knots.CreateUniformKnots(spacing.Step)),
            Rational rational => Calls.Accepted(() => rational.Value ? surface.MakeRational() : surface.MakeNonRational()),
            Bezier or Like => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (this, nameof(NurbsSurface)))),
        };
    }
}
