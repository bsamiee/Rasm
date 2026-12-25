using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ParabolaPoint {
    public static readonly ParabolaPoint Vertex = new(static (start, middle, end) => NurbsCurve.CreateParabolaFromVertex(middle, start, end));
    public static readonly ParabolaPoint Focus = new(static (start, middle, end) => NurbsCurve.CreateParabolaFromFocus(middle, start, end));
    public static readonly ParabolaPoint OnCurve = new(static (start, middle, end) => NurbsCurve.CreateParabolaFromPoints(start, middle, end));

    [UseDelegateFromConstructor]
    internal partial NurbsCurve? Through(Point3d start, Point3d middle, Point3d end);
}

public closed record CatenaryShape {
    public sealed record Through(Point3d Point) : CatenaryShape;

    public sealed record Length(double Value) : CatenaryShape {
        internal double Scale(double chord, double span) {
            double slack = double.Sqrt((Value - chord) / span) * double.Sqrt((Value + chord) / span);
            double ratio = double.Hypot(1d, slack);
            double lower = double.Asinh(slack);
            double halfWidth = Brent.FindRoot(t => double.Sinh(t) / t - ratio, lower, 2d * lower, Precision.DoublePrecision);
            return span / (2d * halfWidth);
        }
    }

    public sealed record Parameter(double Value) : CatenaryShape;

    public sealed record Apex(Point3d Point) : CatenaryShape;
}

public closed record CurveRebuild {
    public sealed record AsIs : CurveRebuild;

    public sealed record Points(int Count) : CurveRebuild;

    public sealed record Refit(double Accuracy) : CurveRebuild;

    public (SweepRebuild Mode, int Points, double Accuracy) Settings
        => Match(static () => (SweepRebuild.None, 0, 0d), static count => (SweepRebuild.Rebuild, count, 0d), static accuracy => (SweepRebuild.Refit, 0, accuracy));

    internal TResult Match<TResult>(Func<TResult> original, Func<int, TResult> rebuild, Func<double, TResult> refit)
        => this switch {
            AsIs => original(),
            Points points => rebuild(points.Count),
            Refit fit => refit(fit.Accuracy),
        };
}

public closed record CurveFit : IOperation<Seq<Point3d>, Shapes<Curve>> {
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

    public sealed record Linear : CurveFit;

    public sealed record Arcuate : CurveFit;

    public sealed record Circular : CurveFit;

    public sealed record Elliptic : CurveFit;

    public sealed record Parabola(ParabolaPoint Middle) : CurveFit;

    public sealed record Catenary(Vector3d Axis, CatenaryShape Shape) : CurveFit {
        public bool Smooth { get; init; } = true;

        public int Points { get; init; } = 20;
    }

    public IO<Shapes<Curve>> Run(Conditions conditions, Seq<Point3d> points)
        => (this, points) switch {
            (Arcuate or Parabola, [var start, var middle, var end]) => Made(() => this is Parabola parabola
                ? parabola.Middle.Through(start, middle, end)
                : new ArcCurve(new Arc(start, middle, end))),
            (Catenary catenary, [var start, var end]) =>
                from chord in IO.lift(() => start.DistanceTo(end) switch {
                    > 0d and < double.PositiveInfinity and var span => Fin.Succ(span),
                    var span => Fault.Of(RhinoReason.OutOfRange, span),
                })
                let span = Vector3d.CrossProduct(end - start, catenary.Axis).Length / catenary.Axis.Length
                from valid in IO.lift(Fault.Unless(catenary.Shape is not CatenaryShape.Length arc
                    || (arc.Value > chord && double.IsFinite(arc.Value) && span is > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, catenary.Shape))
                let normalized = Transform.Scale(start, 1d / chord)
                let restored = Transform.Scale(start, chord)
                from made in Monad.recur<IO, (int Points, double Prior), (Curve Value, (Point3d Apex, double Parameter, double Length, double Deviation) Out)>(
                    (catenary.Points, double.PositiveInfinity), sampled => Calls.Of(() => {
                        Point3d apex;
                        double parameter;
                        double length;
                        double deviation;
                        Point3d near = normalized * end;
                        Curve curve = catenary.Shape switch {
                            CatenaryShape.Through through => Curve.CreateCatenaryCurveThroughPoint(start, near, catenary.Axis, normalized * through.Point,
                                catenary.Smooth, sampled.Points, out apex, out parameter, out length, out deviation),
                            CatenaryShape.Length arc => Curve.CreateCatenaryCurveFromParameter(start, near, catenary.Axis, arc.Scale(chord, span) / chord,
                                catenary.Smooth, sampled.Points, out apex, out parameter, out length, out deviation),
                            CatenaryShape.Parameter shape => Curve.CreateCatenaryCurveFromParameter(start, near, catenary.Axis, shape.Value / chord,
                                catenary.Smooth, sampled.Points, out apex, out parameter, out length, out deviation),
                            CatenaryShape.Apex top => Curve.CreateCatenaryCurveFromApex(start, near, catenary.Axis, normalized * top.Point,
                                catenary.Smooth, sampled.Points, out apex, out parameter, out length, out deviation),
                        };
                        return (curve, (Apex: apex, Parameter: parameter, Length: length, Deviation: deviation));
                    }).Bind(fit => chord * fit.Out.Deviation > conditions.Tolerances.Absolute && fit.Out.Deviation < sampled.Prior
                        ? IO.lift(fit.Value.Dispose).Map(_ => Next.Loop<(int Points, double Prior), (Curve Value, (Point3d Apex, double Parameter, double Length, double Deviation) Out)>(
                            (2 * sampled.Points, fit.Out.Deviation)))
                        : IO.pure(Next.Done<(int Points, double Prior), (Curve Value, (Point3d Apex, double Parameter, double Length, double Deviation) Out)>(fit)))).As()
                from curve in Scopes.Transfer(IO.pure(made.Value), curve => Calls.Accepted(() => curve.Transform(restored)).Map(_ => curve))
                select new Shapes<Curve>(curve) {
                    Findings = [new Finding.Catenary(restored * made.Out.Apex, chord * made.Out.Parameter, chord * made.Out.Length),
                        new Finding.Deviation(chord * made.Out.Deviation)],
                },
            (Arcuate or Parabola or Catenary, _) => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, points.Count)),
            (Polygonal or Controlled or Interpolated or Approximated or Hermite or SubDFriendly or Linear or Circular or Elliptic, [] or [_]) =>
                IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, points.Count)),
            (Polygonal polygon, _) =>
                from line in IO.lift(() => new Polyline(polygon.Closed && points[0] != points[^1] ? points.Add(points[0]) : points))
                from merged in polygon.MergeAngle.Traverse(angle => IO.lift(() => line.MergeColinearSegments(angle, polygon.Closed))).As()
                from curve in Made(() => new PolylineCurve(line))
                select curve,
            (Interpolated fit, _) => Made(() => Curve.CreateInterpolatedCurve(points, fit.Degree, fit.Knots,
                Conversions.Unset(fit.Tangents.Start), Conversions.Unset(fit.Tangents.End))),
            (Controlled fit, _) => Made(() => fit.Periodic ? NurbsCurve.Create(periodic: true, fit.Degree, points) : Curve.CreateControlPointCurve(points, fit.Degree)),
            (Approximated fit, _) => Made(() => NurbsCurve.CreateFromFitPoints(points, fit.Accuracy.IfNone(conditions.Tolerances.Absolute), fit.Degree, fit.Periodic,
                Conversions.Unset(fit.Tangents.Start), Conversions.Unset(fit.Tangents.End))),
            (Hermite fit, _) => Made(() => NurbsCurve.CreateHSpline(points, Conversions.Unset(fit.Tangents.Start), Conversions.Unset(fit.Tangents.End))),
            (SubDFriendly fit, _) => Made(() => NurbsCurve.CreateSubDFriendly(points, fit.Interpolate, fit.Periodic)),
            (Linear, _) => Calls.Accepted(() => (Line.TryFitLineToPoints(points, out Line fitted), fitted)).Bind(fitted => Made(() => new LineCurve(fitted))),
            (Circular, _) => Calls.Accepted(() => (Circle.TryFitCircleToPoints(points, out Circle fitted), fitted)).Bind(fitted => Made(() => new ArcCurve(fitted))),
            (Elliptic, _) => Calls.Accepted(() => (Ellipse.TryFitEllipseToPoints(points, out Ellipse fitted), fitted))
                .Bind(fitted => Made(() => NurbsCurve.CreateFromEllipse(fitted))),
        };

    private static IO<Shapes<Curve>> Made(Func<Curve?> make) => Calls.Of(make).Map(static curve => new Shapes<Curve>(curve));
}
