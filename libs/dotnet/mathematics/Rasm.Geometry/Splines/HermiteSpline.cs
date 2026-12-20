using Rasm.Geometry.Curves;
using Rasm.Geometry.Fields;
using MathNet.Numerics;

namespace Rasm.Geometry.Splines;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class HermiteSpline {
    public Seq<(Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End)> Spans { get; }

    public Bounds Bounds {
        get {
            static (double Min, double Max) AxisRange(double p0, double p1, double p2, double p3) {
                double a = -p0 + 3d * p1 - 3d * p2 + p3;
                double b = p0 - 2d * p1 + p2;
                double c = p1 - p0;
                return CurveSampling.Extrema(p0, p3, (a, 2d * b, c), u => {
                    double s = 1d - u;
                    return s * s * s * p0 + 3d * s * u * (s * p1 + u * p2) + u * u * u * p3;
                });
            }

            Seq<Bounds> boxes = Spans.Map(static span => {
                (double minX, double maxX) = AxisRange(span.Start.X, span.StartControl.X, span.EndControl.X, span.End.X);
                (double minY, double maxY) = AxisRange(span.Start.Y, span.StartControl.Y, span.EndControl.Y, span.End.Y);
                (double minZ, double maxZ) = AxisRange(span.Start.Z, span.StartControl.Z, span.EndControl.Z, span.End.Z);
                return Bounds.Of(new(minX, minY, minZ), new(maxX, maxY, maxZ));
            }).Strict();
            return boxes.Tail.Fold(boxes[0], static (held, next) => held.Union(next));
        }
    }

    public (Vector3D<double> Point, Vector3D<double> Velocity, Vector3D<double> Acceleration) Evaluate(double t) {
        int index = double.IsFinite(t) ? (int)double.Clamp(double.Floor(t), 0, Spans.Count - 1) : 0;
        double u = t - index;
        double s = 1d - u;
        (Vector3D<double> p0, Vector3D<double> p1, Vector3D<double> p2, Vector3D<double> p3) = Spans[index];
        Vector3D<double> point = s * s * s * p0 + 3d * s * u * (s * p1 + u * p2) + u * u * u * p3;
        Vector3D<double> velocity = Velocity((p0, p1, p2, p3), u);
        Vector3D<double> acceleration = 6d * (s * (p2 - 2d * p1 + p0) + u * (p3 - 2d * p2 + p1));
        return (point, velocity, acceleration);
    }

    public Vector3D<double> At(double t) => Evaluate(t).Point;

    public Vector3D<double> Derivative(double t) => Evaluate(t).Velocity;

    public double Curvature(double t) {
        (_, Vector3D<double> velocity, Vector3D<double> acceleration) = Evaluate(t);
        return CurveSampling.Curvature(velocity, acceleration);
    }

    public double Length(double relativeAccuracy = 1e-10d)
        => Spans.Sum(span => Integrate.GaussKronrod(u => Velocity(span, u).Norm, 0d, 1d, relativeAccuracy));

    private static Vector3D<double> Velocity(
        (Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End) span, double t) {
        double s = 1d - t;
        return 3d * (s * s * (span.StartControl - span.Start) + 2d * s * t * (span.EndControl - span.StartControl) + t * t * (span.End - span.EndControl));
    }

    public Fin<Seq<(double Parameter, Vector3D<double> Point, Vector3D<double> Tangent)>> Sample(double chordTolerance, int maxDepth = 12) {
        Option<((Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End) First,
                (Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End) Second)> Split(
            (Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End) span, int _) {
            (Vector3D<double> p0, Vector3D<double> p1, Vector3D<double> p2, Vector3D<double> p3) = span;
            double flatness = 0.75d * double.Max((p1 - (2d / 3d * p0 + p3 / 3d)).Norm, (p2 - (p0 / 3d + 2d / 3d * p3)).Norm);
            Vector3D<double> q0 = p0 / 2d + p1 / 2d;
            Vector3D<double> q1 = p1 / 2d + p2 / 2d;
            Vector3D<double> q2 = p2 / 2d + p3 / 2d;
            Vector3D<double> r0 = q0 / 2d + q1 / 2d;
            Vector3D<double> r1 = q1 / 2d + q2 / 2d;
            Vector3D<double> middle = r0 / 2d + r1 / 2d;
            return flatness <= chordTolerance ? None : Some(((p0, q0, r0, middle), (middle, r1, q2, p3)));
        }

        return CurveSampling.Tolerance(chordTolerance, maxDepth).Map(_ =>
            (Parameter: 0d, Point: Spans[0].Start, Tangent: Velocity(Spans[0], 0d)).Cons(Spans.Map((span, index) =>
                CurveSampling.Ends(span, index, index + 1d, maxDepth, Split,
                    (panel, _, last) => (Parameter: last, Point: panel.End, Tangent: Velocity(span, last - index)))).Flatten()).Strict());
    }

    // --- [CONSTRUCTION]

    public static Fin<HermiteSpline> Through(Seq<(Vector3D<double> Point, Vector3D<double> In, Vector3D<double> Out)> stations)
        => guard<Error>(stations.Count >= 2, () => new GeometryReason.Cardinality<int>(stations.Count)).ToFin()
            .Bind(_ => FromSpans(stations.Zip(stations.Tail, static (start, end) => Controls(start.Point, end.Point, start.Out, end.In)).Strict()));

    public static Fin<HermiteSpline> KochanekBartels(Seq<Vector3D<double>> points, double tension, double continuity, double bias,
        Option<(Vector3D<double> Before, Vector3D<double> After)> neighbors = default) {
        double left = (1d - tension) * (1d + bias) / 2d;
        double right = (1d - tension) * (1d - bias) / 2d;
        return guard<Error>(double.IsFinite(tension) && double.IsFinite(continuity) && double.IsFinite(bias),
                () => new GeometryReason.Range<(double, double, double)>((tension, continuity, bias))).ToFin()
            .Bind(_ => Interpolated(points, neighbors, static _ => 1d, (before, through, after) => (
                (1d + continuity) * left * before.Chord + (1d - continuity) * right * through.Chord,
                (1d - continuity) * left * through.Chord + (1d + continuity) * right * after.Chord)));
    }

    public static Fin<HermiteSpline> CatmullRom(Seq<Vector3D<double>> points, double alpha = 0.5d,
        Option<(Vector3D<double> Before, Vector3D<double> After)> neighbors = default)
        => guard<Error>(alpha is >= 0d and <= 1d, () => new GeometryReason.Range<double>(alpha)).ToFin()
            .Bind(_ => Interpolated(points, neighbors, chord => double.Pow(chord.Norm, alpha), static (before, through, after) =>
                (Tangent(before, through) * through.Interval, Tangent(through, after) * through.Interval)));

    private static Vector3D<double> Tangent((Vector3D<double> Chord, double Interval) before, (Vector3D<double> Chord, double Interval) after)
        => before.Interval > 0d && after.Interval > 0d
            ? before.Chord / before.Interval + after.Chord / after.Interval - (before.Chord + after.Chord) / (before.Interval + after.Interval)
            : default;

    private static Fin<HermiteSpline> Interpolated(Seq<Vector3D<double>> points, Option<(Vector3D<double> Before, Vector3D<double> After)> neighbors,
        Func<Vector3D<double>, double> interval,
        Func<(Vector3D<double> Chord, double Interval), (Vector3D<double> Chord, double Interval), (Vector3D<double> Chord, double Interval),
            (Vector3D<double> Out, Vector3D<double> In)> tangents)
        => from count in guard<Error>(points.Count >= 2, () => new GeometryReason.Cardinality<int>(points.Count)).ToFin()
           let strict = points.Strict()
           let ends = neighbors.IfNone(() => Ends(strict))
           let padded = ends.Before.Cons(strict).Add(ends.After)
           let chords = padded.Zip(padded.Tail, static (start, end) => end - start).Map(chord => (chord, interval(chord))).Strict()
           from spline in FromSpans(strict.Zip(strict.Tail).Map((span, index) => {
               (Vector3D<double> exit, Vector3D<double> enter) = tangents(chords[index], chords[index + 1], chords[index + 2]);
               return Controls(span.First, span.Second, exit, enter);
           }).Strict())
           select spline;

    private static (Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End) Controls(
        Vector3D<double> start, Vector3D<double> end, Vector3D<double> exit, Vector3D<double> enter)
        => (start, start + exit / 3d, end - enter / 3d, end);

    private static Fin<HermiteSpline> FromSpans(
        Seq<(Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End)> spans) {
        static bool Finite((Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End) span)
            => span.Start.IsFinite && span.StartControl.IsFinite && span.EndControl.IsFinite && span.End.IsFinite;
        return spans.ForAll(Finite) ? new HermiteSpline(spans)
            : spans.Map(static (span, index) => guard<Error>(Finite(span),
                    () => new GeometryReason.Range<(Vector3D<double>, Vector3D<double>, Vector3D<double>, Vector3D<double>)>(span, index)).ToFin())
                .Traverse(identity).As().Map(_ => new HermiteSpline(spans));
    }

    private static (Vector3D<double> Before, Vector3D<double> After) Ends(Seq<Vector3D<double>> points)
        => !(points[0] - points[^1]).IsNonZero
            ? (points[^2], points[1])
            : (points[0] + (points[0] - points[1]), points[^1] + (points[^1] - points[^2]));
}
