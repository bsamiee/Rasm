using System.ComponentModel;
using System.Runtime.CompilerServices;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CurveForm : ISingleOperation<Plane, Curve> {
    public sealed record Placed(CurveShape Shape) : CurveForm {
        public double Scale { get; init; } = 1d;
    }

    public sealed record RoundedRectangle(Interval Width, Interval Height, double Radius) : CurveForm;

    public sealed record ConicRectangle(Interval Width, Interval Height, double Rho) : CurveForm;

    public sealed record Polygon(int Sides, double Radius) : CurveForm {
        public bool Circumscribed { get; init; }

        public Option<double> StarRadius { get; init; }
    }

    public sealed record Spiral(double Pitch, double Turns, double StartRadius, double EndRadius) : CurveForm {
        public Option<(Curve Rail, int PointsPerTurn)> Around { get; init; }

        public Option<Interval> Within { get; init; }

        public Option<Point3d> RadiusPoint { get; init; }
    }

    public sealed record Function(Func<double, Point3d> Point, Interval Domain) : CurveForm {
        public Seq<double> Breaks { get; init; }
    }

    public IO<Curve> Run(Conditions conditions, Plane frame)
        => IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame)).Bind(_ => this switch {
            Placed { Shape: var shape, Scale: var scale } =>
                shape.Drawn(conditions, Transform.PlaneToPlane(Plane.WorldXY, frame) * Transform.Scale(Point3d.Origin, scale)),
            RoundedRectangle { Width: var width, Height: var height, Radius: var radius } =>
                Calls.Of(() => Curve.CreateArcCornerRectangle(new Rectangle3d(frame, width, height), radius)),
            ConicRectangle { Width: var width, Height: var height, Rho: var rho } =>
                Calls.Of(() => Curve.CreateConicCornerRectangle(new Rectangle3d(frame, width, height), rho)),
            Polygon { Circumscribed: true, StarRadius.IsSome: true } => IO.fail<Curve>(Fault.Of(RhinoReason.Unsupported, this)),
            Polygon { Sides: < 3 } => IO.fail<Curve>(Fault.Of(RhinoReason.OutOfRange, this)),
            Polygon { Sides: var sides, Radius: var radius, Circumscribed: true } =>
                Calls.Of<Curve>(() => new PolylineCurve(Polyline.CreateCircumscribedPolygon(new Circle(frame, radius), sides))),
            Polygon { Sides: var sides, Radius: var radius, StarRadius: var star } =>
                Calls.Of<Curve>(() => new PolylineCurve(star.Match(
                    Some: inner => Polyline.CreateStarPolygon(new Circle(frame, radius), inner, sides),
                    None: () => Polyline.CreateInscribedPolygon(new Circle(frame, radius), sides)))),
            Spiral { Around.IsNone: true, Within.IsSome: true } => IO.fail<Curve>(Fault.Of(RhinoReason.Unsupported, this)),
            Spiral spiral => spiral.Around.Match(
                Some: rail => Calls.OnGeometry([rail.Rail],
                    from span in IO.lift(() => rail.Rail.Subdomain(spiral.Within))
                    from valid in IO.lift(Fault.Unless(rail.PointsPerTurn > 4, RhinoReason.OutOfRange, rail.PointsPerTurn))
                    from curve in Calls.Of<Curve>(() => NurbsCurve.CreateSpiral(rail.Rail, span.T0, span.T1, spiral.RadiusPoint.IfNone(frame.Origin + frame.XAxis),
                        spiral.Pitch, spiral.Turns, spiral.StartRadius, spiral.EndRadius, rail.PointsPerTurn))
                    select curve),
                None: () => Calls.Of<Curve>(() => NurbsCurve.CreateSpiral(frame.Origin, frame.ZAxis, spiral.RadiusPoint.IfNone(frame.Origin + frame.XAxis),
                    spiral.Pitch, spiral.Turns, spiral.StartRadius, spiral.EndRadius))),
            Function { Point: var point, Domain: var domain, Breaks: var breaks } =>
                from ordered in IO.lift(Fault.Unless(domain is { IsValid: true, IsIncreasing: true }, RhinoReason.OutOfRange, domain)
                    .Bind(_ => Calls.Each(breaks, (at, index) => Fault.Unless(domain.IncludesParameter(at, strict: true)
                        && (index is 0 || breaks[index - 1] < at), RhinoReason.OutOfRange, (domain, at), index))))
                let placed = Transform.PlaneToPlane(Plane.WorldXY, frame)
                from traced in Traced(conditions, t => placed * point(t), domain.T0.Cons(breaks).Add(domain.T1))
                select (Curve)traced,
        });

    internal static IO<NurbsCurve> Traced(Conditions conditions, Func<double, Point3d> point, Seq<double> joins)
        => new Morph.Function(at => point(at.X)).Prepare(conditions).Bind(trace =>
            Appended(joins.Zip(joins.Tail, (start, end) => Scopes.Transfer(Calls.Of(() => {
                using LineCurve span = new(new Line(new Point3d(start, 0d, 0d), new Point3d(end, 0d, 0d)), start, end);
                return span.ToNurbsCurve();
            }), trace.Stepped<NurbsCurve>().Run)))).Bracket();

    private static IO<NurbsCurve> Appended(Seq<IO<NurbsCurve>> pieces)
        => pieces switch {
            [] => IO.fail<NurbsCurve>(Fault.Of(RhinoReason.Missing, nameof(pieces))),
            [var only] => only,
            _ => Scopes.Transfer(pieces[0], first => pieces.Tail
                .IterM(next => Scopes.Acquired(next).Bind(piece => Calls.Accepted(() => first.Append(piece))).Bracket())
                .Bind(_ => IO.lift(Calls.Validated<NurbsCurve>(first, first.ObjectType)))),
        };
}

[Description("A drawing in a frame with X to the right and Y down. Each curve names its subpath in Sources. A return to the starting point ends a curve")]
public sealed record PathOutlines(VectorPath Path) : IOperation<Plane, Shapes<Curve>> {
    public double Scale { get; init; } = 1d;

    public IO<Shapes<Curve>> Run(Conditions conditions, Plane frame) {
        Seq<(VectorSubpath Part, int Index)> routes = Path.Subpaths.Map(static (path, index) => (Path: path, Index: index))
            .Bind(static row => row.Path.Spans.Fold(Seq<VectorSubpath>(), static (parts, span) => parts.Last
                .Filter(part => part.Segments[^1].End != part.Start && span.Start != span.Segment.End)
                .Map(part => parts.Init.Add(part with { Segments = part.Segments.Add(span.Segment) }))
                .IfNone(() => parts.Add(new VectorSubpath(span.Start, [span.Segment]))))
                .Map(part => (part, row.Index))).Strict();
        return Scopes.Transfer(routes.Map(row => IO.lift(row.Part.Curve().Map(static ParametricCurve (joined) => joined))
                .Bind(curve => new CurveForm.Placed(curve) { Scale = Scale }.Run(conditions, frame))))
            .Map(made => new Shapes<Curve>(made) { Sources = routes.Map(static row => Seq(row.Index)).Strict() });
    }
}

public sealed record TextOutlines(string Content, string Font, double Height) : IOperation<Plane, Shapes<Curve>> {
    public System.Drawing.FontStyle Style { get; init; }

    public bool CloseLoops { get; init; }

    public double SmallCaps { get; init; } = 1d;

    public IO<Shapes<Curve>> Run(Conditions conditions, Plane frame)
        => IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame))
            .Bind(_ => Calls.Many(() => Curve.CreateTextOutlines(Content, Font, Height, (int)Style, CloseLoops, frame, SmallCaps, conditions.Tolerances.Absolute)))
            .Map(static outlines => new Shapes<Curve>(outlines));
}

public closed record Catenary(Vector3d Axis) : IOperation<(Point3d Start, Point3d End), Shapes<Curve>> {
    public sealed record Through(Vector3d Axis, Point3d Point) : Catenary(Axis);

    public sealed record Length(Vector3d Axis, double Value) : Catenary(Axis) {
        internal double Scale(double chord, double span) {
            double slack = double.Sqrt((Value - chord) / span) * double.Sqrt((Value + chord) / span);
            double ratio = double.Hypot(1d, slack);
            double lower = double.Asinh(slack);
            double halfWidth = Brent.FindRoot(t => double.Sinh(t) / t - ratio, lower, 2d * lower, Precision.DoublePrecision);
            return span / (2d * halfWidth);
        }
    }

    public sealed record Parameter(Vector3d Axis, double Value) : Catenary(Axis);

    public sealed record Apex(Vector3d Axis, Point3d Point) : Catenary(Axis);

    public bool Smooth { get; init; } = true;

    public int Points { get; init; } = 20;

    public IO<Shapes<Curve>> Run(Conditions conditions, (Point3d Start, Point3d End) subject)
        => from chord in IO.lift(() => subject.Start.DistanceTo(subject.End) switch {
            > 0d and < double.PositiveInfinity and var span => Fin.Succ(span),
            var span => Fault.Of(RhinoReason.OutOfRange, span),
        })
           let span = Vector3d.CrossProduct(subject.End - subject.Start, Axis).Length / Axis.Length
           from valid in IO.lift(Fault.Unless(this is not Length arc
               || (arc.Value > chord && double.IsFinite(arc.Value) && span is > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, this))
           let normalized = Transform.Scale(subject.Start, 1d / chord)
           let restored = Transform.Scale(subject.Start, chord)
           from made in Monad.recur<IO, (int Points, double Prior), (Curve Value, (Point3d Apex, double Parameter, double Length, double Deviation) Out)>(
               (Points, double.PositiveInfinity), sampled => Calls.Of(() => {
                   Point3d apex;
                   double parameter;
                   double length;
                   double deviation;
                   Point3d near = normalized * subject.End;
                   Curve curve = this switch {
                       Through through => Curve.CreateCatenaryCurveThroughPoint(subject.Start, near, Axis, normalized * through.Point,
                           Smooth, sampled.Points, out apex, out parameter, out length, out deviation),
                       Length arc => Curve.CreateCatenaryCurveFromParameter(subject.Start, near, Axis, arc.Scale(chord, span) / chord,
                           Smooth, sampled.Points, out apex, out parameter, out length, out deviation),
                       Parameter shape => Curve.CreateCatenaryCurveFromParameter(subject.Start, near, Axis, shape.Value / chord,
                           Smooth, sampled.Points, out apex, out parameter, out length, out deviation),
                       Apex top => Curve.CreateCatenaryCurveFromApex(subject.Start, near, Axis, normalized * top.Point,
                           Smooth, sampled.Points, out apex, out parameter, out length, out deviation),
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
           };
}

public closed record CurveFit : ISingleOperation<Seq<Point3d>, Curve> {

    // --- [PRIMITIVES]

    public static CurveFit Line { get; } = new Plain(nameof(Line), static points => Calls
        .Accepted(() => (Rhino.Geometry.Line.TryFitLineToPoints(points, out Rhino.Geometry.Line fitted), fitted))
        .Bind(static fitted => Calls.Of<Curve>(() => new LineCurve(fitted))));
    public static CurveFit Arc { get; } = new Plain(nameof(Arc), static points => ByThree(points, static (start, middle, end) => new ArcCurve(new Rhino.Geometry.Arc(start, middle, end))));
    public static CurveFit Circle { get; } = new Plain(nameof(Circle), static points => Calls
        .Accepted(() => (Rhino.Geometry.Circle.TryFitCircleToPoints(points, out Rhino.Geometry.Circle fitted), fitted))
        .Bind(static fitted => Calls.Of<Curve>(() => new ArcCurve(fitted))));
    public static CurveFit Ellipse { get; } = new Plain(nameof(Ellipse), static points => Calls
        .Accepted(() => (Rhino.Geometry.Ellipse.TryFitEllipseToPoints(points, out Rhino.Geometry.Ellipse fitted), fitted))
        .Bind(static fitted => Calls.Of<Curve>(() => NurbsCurve.CreateFromEllipse(fitted))));
    public static CurveFit ParabolaFromVertex { get; } = new Plain(nameof(ParabolaFromVertex), static points => ByThree(points, static (start, middle, end) => NurbsCurve.CreateParabolaFromVertex(middle, start, end)));
    public static CurveFit ParabolaFromFocus { get; } = new Plain(nameof(ParabolaFromFocus), static points => ByThree(points, static (start, middle, end) => NurbsCurve.CreateParabolaFromFocus(middle, start, end)));
    public static CurveFit ParabolaFromPoints { get; } = new Plain(nameof(ParabolaFromPoints), static points => ByThree(points, static (start, middle, end) => NurbsCurve.CreateParabolaFromPoints(start, middle, end)));

    private sealed record Plain(string Name, Func<Seq<Point3d>, IO<Curve>> Fitted) : CurveFit {
        public override string ToString() => Name;
    }

    private static IO<Curve> ByThree(Seq<Point3d> points, Func<Point3d, Point3d, Point3d, Curve?> make, [CallerArgumentExpression(nameof(make))] string expression = "")
        => points is [var start, var middle, var end]
            ? Calls.Of(() => make(start, middle, end), expression)
            : IO.fail<Curve>(Fault.Of(RhinoReason.Mismatched, points.Count));

    // --- [FREEFORM]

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
            (_, [] or [_]) => IO.fail<Curve>(Fault.Of(RhinoReason.Mismatched, points.Count)),
            (Plain plain, _) => plain.Fitted(points),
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
