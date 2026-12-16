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

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EndTangents {
    public Option<Vector3d> Start { get; init; }

    public Option<Vector3d> End { get; init; }
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record CatenaryShape {
    public sealed record Through(Point3d Point) : CatenaryShape;

    public sealed record Length(double Value) : CatenaryShape;

    public sealed record Parameter(double Value) : CatenaryShape;

    public sealed record Apex(Point3d Point) : CatenaryShape;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record CurveRebuild {
    public sealed record AsIs : CurveRebuild;

    public sealed record Points(int Count) : CurveRebuild;

    public sealed record Refit(double Accuracy) : CurveRebuild;

    public (int Points, double Accuracy) Settings
        => this switch {
            AsIs => (0, 0d),
            Points { Count: var count } => (count, 0d),
            Refit { Accuracy: var accuracy } => (0, accuracy),
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record CurveFit : IOperation<Seq<Point3d>, Shapes<Curve>> {

    // --- [CASES]

    public sealed record Polygonal : CurveFit {
        public bool Closed { get; init; }

        public Option<double> MergeAngle { get; init; }
    }

    public sealed record Interpolated : CurveFit {
        public int Degree { get; init; } = 3;

        public CurveKnotStyle Knots { get; init; } = CurveKnotStyle.Chord;

        public EndTangents Tangents { get; init; } = new();
    }

    public sealed record Controlled : CurveFit {
        public int Degree { get; init; } = 3;

        public bool Periodic { get; init; }
    }

    public sealed record Approximated : CurveFit {
        public int Degree { get; init; } = 3;

        public bool Periodic { get; init; }

        public EndTangents Tangents { get; init; } = new();

        public Option<double> Accuracy { get; init; }
    }

    public sealed record Hermite : CurveFit {
        public EndTangents Tangents { get; init; } = new();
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

    // --- [RUN]

    public IO<Shapes<Curve>> Run(Conditions conditions, Seq<Point3d> points)
        => this switch {
            Polygonal { Closed: var closed, MergeAngle: var merge } =>
                from line in IO.lift(() => new Polyline(closed ? points.Add(points[0]) : points))
                from merged in merge.Traverse(angle => IO.lift(() => line.MergeColinearSegments(angle, closed))).As()
                from curve in Products.Of<Curve>(() => new PolylineCurve(line))
                select new Shapes<Curve>(curve),
            Interpolated { Degree: var degree, Knots: var knots, Tangents: var tangents } => Made(() =>
                Curve.CreateInterpolatedCurve(points, degree, knots, Conversions.Unset(tangents.Start), Conversions.Unset(tangents.End))),
            Controlled { Degree: var degree, Periodic: var periodic } => Made(() => periodic ? NurbsCurve.Create(periodic: true, degree, points) : Curve.CreateControlPointCurve(points, degree)),
            Approximated { Degree: var degree, Periodic: var periodic, Tangents: var tangents, Accuracy: var accuracy } => Made(() =>
                NurbsCurve.CreateFromFitPoints(points, accuracy.IfNone(conditions.Tolerances.Absolute), degree, periodic, Conversions.Unset(tangents.Start), Conversions.Unset(tangents.End))),
            Hermite { Tangents: var tangents } => (tangents.Start.IsSome, tangents.End.IsSome) switch {
                (false, false) => Made(() => NurbsCurve.CreateHSpline(points)),
                (true, true) => Made(() => NurbsCurve.CreateHSpline(points, Conversions.Unset(tangents.Start), Conversions.Unset(tangents.End))),
                _ => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Unsupported, (nameof(EndTangents.Start), nameof(EndTangents.End)))),
            },
            SubDFriendly { Interpolate: var interpolate, Periodic: var periodic } => Made(() => NurbsCurve.CreateSubDFriendly(points, interpolate, periodic)),
            Linear => Products.Accepted(() => (Line.TryFitLineToPoints(points, out Line fitted), fitted)).Bind(fitted => Made(() => new LineCurve(fitted))),
            Arcuate => points switch {
                [var start, var middle, var end] => Made(() => new ArcCurve(new Arc(start, middle, end))),
                _ => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, points.Count)),
            },
            Circular => Products.Accepted(() => (Circle.TryFitCircleToPoints(points, out Circle fitted), fitted)).Bind(fitted => Made(() => new ArcCurve(fitted))),
            Elliptic => Products.Accepted(() => (Ellipse.TryFitEllipseToPoints(points, out Ellipse fitted), fitted))
                .Bind(fitted => Made(() => NurbsCurve.CreateFromEllipse(fitted))),
            Parabola { Middle: var middle } => points switch {
                [var start, var inner, var end] => Made(() => middle.Through(start, inner, end)),
                _ => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, points.Count)),
            },
            Catenary { Axis: var axis, Shape: var shape, Smooth: var smooth, Points: var count } => points switch {
                [var start, var end] =>
                    from made in shape switch {
                        CatenaryShape.Through { Point: var through } => Products.Of(() =>
                            (Curve.CreateCatenaryCurveThroughPoint(start, end, axis, through, smooth, count, out Point3d apex, out double parameter, out double length, out double deviation), (Apex: apex, Parameter: parameter, Length: length, Deviation: deviation))),
                        CatenaryShape.Length { Value: var value } => Products.Of(() =>
                            (Curve.CreateCatenaryCurveFromLength(start, end, axis, value, smooth, count, out Point3d apex, out double parameter, out double length, out double deviation), (Apex: apex, Parameter: parameter, Length: length, Deviation: deviation))),
                        CatenaryShape.Parameter { Value: var value } => Products.Of(() =>
                            (Curve.CreateCatenaryCurveFromParameter(start, end, axis, value, smooth, count, out Point3d apex, out double parameter, out double length, out double deviation), (Apex: apex, Parameter: parameter, Length: length, Deviation: deviation))),
                        CatenaryShape.Apex { Point: var top } => Products.Of(() =>
                            (Curve.CreateCatenaryCurveFromApex(start, end, axis, top, smooth, count, out Point3d apex, out double parameter, out double length, out double deviation), (Apex: apex, Parameter: parameter, Length: length, Deviation: deviation))),
                    }
                    select new Shapes<Curve>(made.Value) {
                        Findings = [new Finding.Catenary(made.Out.Apex, made.Out.Parameter, made.Out.Length), new Finding.Deviation(made.Out.Deviation)],
                    },
                _ => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, points.Count)),
            },
        };

    private static IO<Shapes<Curve>> Made(Func<Curve?> make) => Products.Of(make).Map(static curve => new Shapes<Curve>(curve));
}
