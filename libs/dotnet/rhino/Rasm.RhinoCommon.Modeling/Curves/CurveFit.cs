using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CurvePrimitive : ISingleOperation<Seq<Point3d>, Curve> {
    public static readonly CurvePrimitive Line = new(static points => Calls
        .Accepted(() => (Rhino.Geometry.Line.TryFitLineToPoints(points, out Rhino.Geometry.Line fitted), fitted))
        .Bind(static fitted => Calls.Of<Curve>(() => new LineCurve(fitted))));
    public static readonly CurvePrimitive Arc = new(static points => ByThree(points, static (start, middle, end) => new ArcCurve(new Rhino.Geometry.Arc(start, middle, end))));
    public static readonly CurvePrimitive Circle = new(static points => Calls
        .Accepted(() => (Rhino.Geometry.Circle.TryFitCircleToPoints(points, out Rhino.Geometry.Circle fitted), fitted))
        .Bind(static fitted => Calls.Of<Curve>(() => new ArcCurve(fitted))));
    public static readonly CurvePrimitive Ellipse = new(static points => Calls
        .Accepted(() => (Rhino.Geometry.Ellipse.TryFitEllipseToPoints(points, out Rhino.Geometry.Ellipse fitted), fitted))
        .Bind(static fitted => Calls.Of<Curve>(() => NurbsCurve.CreateFromEllipse(fitted))));
    public static readonly CurvePrimitive ParabolaFromVertex = new(static points => ByThree(points, static (start, middle, end) => NurbsCurve.CreateParabolaFromVertex(middle, start, end)));
    public static readonly CurvePrimitive ParabolaFromFocus = new(static points => ByThree(points, static (start, middle, end) => NurbsCurve.CreateParabolaFromFocus(middle, start, end)));
    public static readonly CurvePrimitive ParabolaFromPoints = new(static points => ByThree(points, static (start, middle, end) => NurbsCurve.CreateParabolaFromPoints(start, middle, end)));

    [UseDelegateFromConstructor]
    private partial IO<Curve> Fitted(Seq<Point3d> points);

    public IO<Curve> Run(Conditions conditions, Seq<Point3d> points)
        => points.Count >= 2 ? Fitted(points) : IO.fail<Curve>(Fault.Of(RhinoReason.Mismatched, points.Count));

    private static IO<Curve> ByThree(Seq<Point3d> points, Func<Point3d, Point3d, Point3d, Curve?> make, [CallerArgumentExpression(nameof(make))] string expression = "")
        => points is [var start, var middle, var end]
            ? Calls.Of(() => make(start, middle, end), expression)
            : IO.fail<Curve>(Fault.Of(RhinoReason.Mismatched, points.Count));
}

public closed record CurveFit : ISingleOperation<Seq<Point3d>, Curve> {
    public sealed record Polygonal : CurveFit {
        public bool Closed { get; init; }

        public Option<double> MergeAngle { get; init; }
    }

    public sealed record Interpolated : CurveFit {
        public int Degree { get; init; } = 3;

        public CurveKnotStyle Knots { get; init; } = CurveKnotStyle.Chord;

        public (Option<Vector3d> Start, Option<Vector3d> End) Tangents { get; init; }
    }

    public sealed record Controlled : CurveFit {
        public int Degree { get; init; } = 3;

        public bool Periodic { get; init; }
    }

    public sealed record Approximated : CurveFit {
        public int Degree { get; init; } = 3;

        public bool Periodic { get; init; }

        public (Option<Vector3d> Start, Option<Vector3d> End) Tangents { get; init; }

        public Option<double> Accuracy { get; init; }
    }

    public sealed record Hermite : CurveFit {
        public (Option<Vector3d> Start, Option<Vector3d> End) Tangents { get; init; }
    }

    public sealed record SubDFriendly : CurveFit {
        public bool Interpolate { get; init; } = true;

        public bool Periodic { get; init; }
    }

    public IO<Curve> Run(Conditions conditions, Seq<Point3d> points)
        => (this, points) switch {
            (Polygonal or Controlled or Interpolated or Approximated or Hermite or SubDFriendly, [] or [_]) =>
                IO.fail<Curve>(Fault.Of(RhinoReason.Mismatched, points.Count)),
            (Polygonal polygon, _) =>
                from line in IO.lift(() => new Polyline(polygon.Closed && points[0] != points[^1] ? points.Add(points[0]) : points))
                from merged in polygon.MergeAngle.Traverse(angle => IO.lift(() => line.MergeColinearSegments(angle, polygon.Closed))).As()
                from curve in Calls.Of<Curve>(() => new PolylineCurve(line))
                select curve,
            (Interpolated fit, _) => Calls.Of<Curve>(() => Curve.CreateInterpolatedCurve(points, fit.Degree, fit.Knots,
                Conversions.Unset(fit.Tangents.Start), Conversions.Unset(fit.Tangents.End))),
            (Controlled fit, _) => Calls.Of<Curve>(() => fit.Periodic ? NurbsCurve.Create(periodic: true, fit.Degree, points) : Curve.CreateControlPointCurve(points, fit.Degree)),
            (Approximated fit, _) => Calls.Of<Curve>(() => NurbsCurve.CreateFromFitPoints(points, fit.Accuracy.IfNone(conditions.Tolerances.Absolute), fit.Degree, fit.Periodic,
                Conversions.Unset(fit.Tangents.Start), Conversions.Unset(fit.Tangents.End))),
            (Hermite fit, _) => Calls.Of<Curve>(() => NurbsCurve.CreateHSpline(points, Conversions.Unset(fit.Tangents.Start), Conversions.Unset(fit.Tangents.End))),
            (SubDFriendly fit, _) => Calls.Of<Curve>(() => NurbsCurve.CreateSubDFriendly(points, fit.Interpolate, fit.Periodic)),
        };
}
