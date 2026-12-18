using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using MathNet.Numerics;
using MathNet.Numerics.Distributions;
using MathNet.Numerics.LinearAlgebra;

namespace Rasm.Geometry;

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
                return QuadraticRoots(a, 2d * b, c)
                    .Filter(static u => u is > 0d and < 1d)
                    .Map(u => {
                        double s = 1d - u;
                        return s * s * s * p0 + 3d * s * u * (s * p1 + u * p2) + u * u * u * p3;
                    })
                    .Fold((Min: double.Min(p0, p3), Max: double.Max(p0, p3)),
                        static (range, value) => (double.Min(range.Min, value), double.Max(range.Max, value)));
            }

            Seq<Bounds> boxes = Spans.Map(static span => {
                (double minX, double maxX) = AxisRange(span.Start.X, span.StartControl.X, span.EndControl.X, span.End.X);
                (double minY, double maxY) = AxisRange(span.Start.Y, span.StartControl.Y, span.EndControl.Y, span.End.Y);
                (double minZ, double maxZ) = AxisRange(span.Start.Z, span.StartControl.Z, span.EndControl.Z, span.End.Z);
                return Geometry.Bounds.Of(new(minX, minY, minZ), new(maxX, maxY, maxZ));
            }).Strict();
            return boxes.Tail.Fold(boxes[0], static (held, next) => held.Union(next));
        }
    }

    public (Vector3D<double> Point, Vector3D<double> Velocity, Vector3D<double> Acceleration) Evaluate(double t) {
        int index = double.IsFinite(t) ? int.Clamp((int)double.Floor(t), 0, Spans.Count - 1) : 0;
        double u = t - index;
        double s = 1d - u;
        (Vector3D<double> p0, Vector3D<double> p1, Vector3D<double> p2, Vector3D<double> p3) = Spans[index];
        Vector3D<double> point = s * s * s * p0 + 3d * s * u * (s * p1 + u * p2) + u * u * u * p3;
        Vector3D<double> velocity = 3d * (s * s * (p1 - p0) + 2d * s * u * (p2 - p1) + u * u * (p3 - p2));
        Vector3D<double> acceleration = 6d * (s * (p2 - 2d * p1 + p0) + u * (p3 - 2d * p2 + p1));
        return (point, velocity, acceleration);
    }

    public Vector3D<double> At(double t) => Evaluate(t).Point;

    public Vector3D<double> Derivative(double t) => Evaluate(t).Velocity;

    public double Curvature(double t) {
        (_, Vector3D<double> velocity, Vector3D<double> acceleration) = Evaluate(t);
        double speed = velocity.Norm;
        return speed switch {
            > 0d and < double.PositiveInfinity => velocity.CrossExact(acceleration).Norm / (speed * speed * speed),
            _ => 0d,
        };
    }

    public double Length(double relativeAccuracy = 1e-10d)
        => Spans.Sum(span => Integrate.GaussKronrod(u => {
            double s = 1d - u;
            return (3d * (s * s * (span.StartControl - span.Start) + 2d * s * u * (span.EndControl - span.StartControl) + u * u * (span.End - span.EndControl))).Norm;
        }, 0d, 1d, relativeAccuracy));

    public Fin<Seq<(double Parameter, Vector3D<double> Point, Vector3D<double> Tangent)>> Sample(double chordTolerance, int maxDepth = 12)
        => (guard<Error>(chordTolerance is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(chordTolerance)).ToFin(),
            guard<Error>(maxDepth is >= 0 and <= 20, () => new GeometryError.Range<int>(maxDepth)).ToFin())
            .Apply(static (_, _) => unit).As()
            .Map(_ => {
                Seq<(double Parameter, Vector3D<double> Point, Vector3D<double> Tangent)> Subdivide(
                    Vector3D<double> p0, Vector3D<double> p1, Vector3D<double> p2, Vector3D<double> p3,
                    double t0, double t1, int depth) {
                    double flatness = 0.75d * double.Max((p1 - (2d * p0 + p3) / 3d).Norm, (p2 - (p0 + 2d * p3) / 3d).Norm);
                    Vector3D<double> q0 = (p0 + p1) / 2d;
                    Vector3D<double> q1 = (p1 + p2) / 2d;
                    Vector3D<double> q2 = (p2 + p3) / 2d;
                    Vector3D<double> r0 = (q0 + q1) / 2d;
                    Vector3D<double> r1 = (q1 + q2) / 2d;
                    Vector3D<double> mid = (r0 + r1) / 2d;
                    double tm = (t0 + t1) / 2d;
                    return depth >= maxDepth || flatness <= chordTolerance
                        ? [(t1, p3, 3d * (p3 - p2))]
                        : Subdivide(p0, q0, r0, mid, t0, tm, depth + 1) + Subdivide(mid, r1, q2, p3, tm, t1, depth + 1);
                }

                (double, Vector3D<double>, Vector3D<double>) first = (0d, Spans[0].Start, 3d * (Spans[0].StartControl - Spans[0].Start));
                return first.Cons(Spans.Map((span, index) => Subdivide(span.Start, span.StartControl, span.EndControl, span.End, index, index + 1d, 0)).Flatten()).Strict();
            });

    // --- [CONSTRUCTION]

    public static Fin<HermiteSpline> Through(Seq<(Vector3D<double> Point, Vector3D<double> In, Vector3D<double> Out)> stations)
        => from count in guard<Error>(stations.Count >= 2, () => new GeometryError.Cardinality<int>(stations.Count)).ToFin()
           let spans = stations.Zip(stations.Tail, static (start, end) =>
               (Start: start.Point, StartControl: start.Point + start.Out / 3d, EndControl: end.Point - end.In / 3d, End: end.Point)).Strict()
           from finite in ValidatedSpans(spans)
           select new HermiteSpline(finite);

    public static Fin<HermiteSpline> Tcb(Seq<Vector3D<double>> points, double tension, double continuity, double bias,
        Option<(Vector3D<double> Before, Vector3D<double> After)> neighbors = default)
        => from valid in (guard<Error>(points.Count >= 2, () => new GeometryError.Cardinality<int>(points.Count)).ToFin(),
                guard<Error>(double.IsFinite(tension) && double.IsFinite(continuity) && double.IsFinite(bias),
                    () => new GeometryError.Range<(double, double, double)>((tension, continuity, bias))).ToFin())
               .Apply(static (_, _) => unit).As()
           let strict = points.Strict()
           let ends = neighbors.IfNone(() => (strict[0] - strict[^1]).IsNonZero
               ? (strict[0] + (strict[0] - strict[1]), strict[^1] + (strict[^1] - strict[^2]))
               : (strict[^2], strict[1]))
           let before = (1d - tension) * (1d + bias) / 2d
           let after = (1d - tension) * (1d - bias) / 2d
           let inLeft = (1d - continuity) * before
           let inRight = (1d + continuity) * after
           let outLeft = (1d + continuity) * before
           let outRight = (1d - continuity) * after
           let last = strict.Count - 1
           let spans = toSeq(Enumerable.Range(0, last).Select(index => {
               Vector3D<double> start = strict[index];
               Vector3D<double> end = strict[index + 1];
               Vector3D<double> previous = index is 0 ? ends.Before : strict[index - 1];
               Vector3D<double> following = index + 1 == last ? ends.After : strict[index + 2];
               Vector3D<double> left = start - previous;
               Vector3D<double> middle = end - start;
               Vector3D<double> right = following - end;
               return (Start: start, StartControl: start + (outLeft * left + outRight * middle) / 3d, EndControl: end - (inLeft * middle + inRight * right) / 3d, End: end);
           })).Strict()
           from finite in ValidatedSpans(spans)
           select new HermiteSpline(finite);

    public static Fin<HermiteSpline> CatmullRom(Seq<Vector3D<double>> points, double alpha = 0.5d,
        Option<(Vector3D<double> Before, Vector3D<double> After)> neighbors = default)
        => from valid in (guard<Error>(points.Count >= 2, () => new GeometryError.Cardinality<int>(points.Count)).ToFin(),
                guard<Error>(alpha is >= 0d and <= 1d, () => new GeometryError.Range<double>(alpha)).ToFin())
               .Apply(static (_, _) => unit).As()
           let strict = points.Strict()
           let ends = neighbors.IfNone(() => (strict[0] - strict[^1]).IsNonZero
               ? (strict[0] + (strict[0] - strict[1]), strict[^1] + (strict[^1] - strict[^2]))
               : (strict[^2], strict[1]))
           let extended = ends.Before.Cons(strict).Add(ends.After).Strict()
           let knots = extended.Zip(extended.Tail, (a, b) => double.Pow((b - a).Norm, alpha)).Strict()
           let last = strict.Count - 1
           let spans = toSeq(Enumerable.Range(0, last).Select(index => {
               Vector3D<double> p0 = extended[index];
               Vector3D<double> p1 = extended[index + 1];
               Vector3D<double> p2 = extended[index + 2];
               Vector3D<double> p3 = extended[index + 3];
               double dt0 = knots[index];
               double dt1 = knots[index + 1];
               double dt2 = knots[index + 2];
               Vector3D<double> tOut = dt0 > 0d && dt1 > 0d
                   ? ((p1 - p0) / dt0 - (p2 - p0) / (dt0 + dt1) + (p2 - p1) / dt1) * dt1
                   : default;
               Vector3D<double> tIn = dt1 > 0d && dt2 > 0d
                   ? ((p2 - p1) / dt1 - (p3 - p1) / (dt1 + dt2) + (p3 - p2) / dt2) * dt1
                   : default;
               return (Start: p1, StartControl: p1 + tOut / 3d, EndControl: p2 - tIn / 3d, End: p2);
           })).Strict()
           from finite in ValidatedSpans(spans)
           select new HermiteSpline(finite);

    private static Fin<Seq<(Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End)>> ValidatedSpans(
        Seq<(Vector3D<double> Start, Vector3D<double> StartControl, Vector3D<double> EndControl, Vector3D<double> End)> spans)
        => spans.ForAll(static span => span.Start.IsFinite && span.StartControl.IsFinite && span.EndControl.IsFinite && span.End.IsFinite)
            ? Fin.Succ(spans)
            : spans.Map(static (span, index) => guard<Error>(
                span.Start.IsFinite && span.StartControl.IsFinite && span.EndControl.IsFinite && span.End.IsFinite,
                    () => new GeometryError.Range<(Vector3D<double>, Vector3D<double>, Vector3D<double>, Vector3D<double>)>(span, index)).ToFin())
                .Traverse(identity).As().Map(_ => spans);

    internal static Seq<double> QuadraticRoots(double a, double b, double c)
        => (double.Abs(a) <= 1e-14d * double.Max(1d, double.Max(double.Abs(b), double.Abs(c))), b * b - 4d * a * c) switch {
            (true, _) => b is not 0d ? [-c / b] : [],
            (false, < 0d) => [],
            (false, 0d) => [-b / (2d * a)],
            (false, var discriminant) => (-0.5d * (b + double.CopySign(double.Sqrt(discriminant), b))) switch {
                0d => [0d],
                var q => [q / a, c / q],
            },
        };
}

[ValueObject<double>]
[ValidationError<GeometryError>]
public sealed partial class ConicRho {
    [MethodShape]
    public static Fin<ConicRho> Validated(double value) => TryCreate(value, out ConicRho? rho, out GeometryError? fault) ? rho : fault;

    static partial void ValidateFactoryArguments(ref GeometryError? validationError, ref double value) => validationError = value is > 0d and < 1d ? null : new GeometryError.Range<double>(value);
}

public sealed record RationalQuadratic {
    private RationalQuadratic(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, double weight) => (Start, Apex, End, Weight) = (start, apex, end, weight);
    public Vector3D<double> Start { get; }
    public Vector3D<double> Apex { get; }
    public Vector3D<double> End { get; }
    public double Weight { get; }

    public Bounds Bounds {
        get {
            (double Min, double Max) AxisRange(double p0, double p1, double p2) {
                double d1 = p1 - p0;
                double d2 = p2 - p0;
                return HermiteSpline.QuadraticRoots((Weight - 1d) * d2, d2 - 2d * Weight * d1, Weight * d1)
                    .Filter(static t => t is > 0d and < 1d)
                    .Map(t => {
                        double s = 1d - t;
                        double b0 = s * s;
                        double b1 = 2d * s * t * Weight;
                        double b2 = t * t;
                        return (b0 * p0 + b1 * p1 + b2 * p2) / (b0 + b1 + b2);
                    })
                    .Fold((Min: double.Min(p0, p2), Max: double.Max(p0, p2)),
                        static (range, value) => (double.Min(range.Min, value), double.Max(range.Max, value)));
            }

            (double minX, double maxX) = AxisRange(Start.X, Apex.X, End.X);
            (double minY, double maxY) = AxisRange(Start.Y, Apex.Y, End.Y);
            (double minZ, double maxZ) = AxisRange(Start.Z, Apex.Z, End.Z);
            return Geometry.Bounds.Of(new(minX, minY, minZ), new(maxX, maxY, maxZ));
        }
    }

    public Vector3D<double> At(double t) {
        double s = 1d - t;
        double b0 = s * s;
        double b1 = 2d * s * t * Weight;
        double b2 = t * t;
        return (b0 * Start + b1 * Apex + b2 * End) / (b0 + b1 + b2);
    }

    public Vector3D<double> Derivative(double t) {
        double s = 1d - t;
        double b0 = s * s;
        double b1 = 2d * s * t * Weight;
        double b2 = t * t;
        double w = b0 + b1 + b2;
        Vector3D<double> numerator = b0 * Start + b1 * Apex + b2 * End;
        Vector3D<double> numeratorDerivative = 2d * (s * (Weight * Apex - Start) + t * (End - Weight * Apex));
        double weightDerivative = 2d * (Weight - 1d) * (1d - 2d * t);
        return (numeratorDerivative * w - numerator * weightDerivative) / (w * w);
    }

    public double Length(double relativeAccuracy = 1e-10d)
        => Integrate.GaussKronrod(t => Derivative(t).Norm, 0d, 1d, relativeAccuracy);

    public Fin<(RationalQuadratic First, RationalQuadratic Second)> Split(double t)
        => guard<Error>(t is > 0d and < 1d, () => new GeometryError.Range<double>(t)).ToFin()
            .Map(_ => {
                double s = 1d - t;
                double w01 = s + t * Weight;
                double w12 = s * Weight + t;
                double wMid = s * w01 + t * w12;
                double root = double.Sqrt(wMid);
                Vector3D<double> q01 = (s * Start + t * Weight * Apex) / w01;
                Vector3D<double> q12 = (s * Weight * Apex + t * End) / w12;
                Vector3D<double> mid = (s * w01 * q01 + t * w12 * q12) / wMid;
                return (new RationalQuadratic(Start, q01, mid, w01 / root), new RationalQuadratic(mid, q12, End, w12 / root));
            });

    public Fin<Seq<(double Parameter, Vector3D<double> Point)>> Sample(double chordTolerance, int maxDepth = 12)
        => (guard<Error>(chordTolerance is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(chordTolerance)).ToFin(),
            guard<Error>(maxDepth is >= 0 and <= 20, () => new GeometryError.Range<int>(maxDepth)).ToFin())
            .Apply(static (_, _) => unit).As()
            .Map(_ => {
                Seq<(double Parameter, Vector3D<double> Point)> Subdivide(RationalQuadratic segment, double t0, double t1, int depth) {
                    Vector3D<double> mid = segment.At(0.5d);
                    double deviation = (mid - (segment.Start + segment.End) / 2d).Norm;
                    return depth >= maxDepth || deviation <= chordTolerance
                        ? [(t1, segment.End)]
                        : segment.Split(0.5d).Match(
                            Succ: halves => {
                                double tm = (t0 + t1) / 2d;
                                return Subdivide(halves.First, t0, tm, depth + 1) + Subdivide(halves.Second, tm, t1, depth + 1);
                            },
                            Fail: _ => [(t1, segment.End)]);
                }

                return (0d, Start).Cons(Subdivide(this, 0d, 1d, 0)).Strict();
            });

    // --- [CONSTRUCTION]

    public static Fin<RationalQuadratic> Validated(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, double weight)
        => (guard<Error>(start.IsFinite && apex.IsFinite && end.IsFinite,
                () => new GeometryError.Range<(Vector3D<double>, Vector3D<double>, Vector3D<double>)>((start, apex, end))).ToFin(),
            guard<Error>(weight is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(weight)).ToFin())
            .Apply((_, _) => new RationalQuadratic(start, apex, end, weight)).As();

    public static Fin<RationalQuadratic> Rho(Vector3D<double> start, Vector3D<double> apex, Vector3D<double> end, ConicRho rho)
        => guard<Error>(start.IsFinite && apex.IsFinite && end.IsFinite,
                () => new GeometryError.Range<(Vector3D<double>, Vector3D<double>, Vector3D<double>)>((start, apex, end))).ToFin()
            .Map(_ => new RationalQuadratic(start, apex, end, (double)rho / (1d - (double)rho)));

    public static Fin<RationalQuadratic> Hyperbola(double a, double b, ParameterSpan u)
        => from valid in guard<Error>((a, b) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity),
            () => new GeometryError.Range<(double, double)>((a, b))).ToFin()
           let weight = double.Cosh(u.Length / 2d)
           let start = Branch(a, b, u.Start)
           let apex = Branch(a, b, u.Start + u.Length / 2d) / weight
           let end = Branch(a, b, u.End)
           from finite in guard<Error>(double.IsFinite(weight) && start.IsFinite && apex.IsFinite && end.IsFinite,
               () => new GeometryError.Range<(double, double, ParameterSpan)>((a, b, u))).ToFin()
           select new RationalQuadratic(start, apex, end, weight);

    public static Fin<RationalQuadratic> Ellipse(double a, double b, ParameterSpan angle)
        => from valid in (guard<Error>((a, b) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity),
                () => new GeometryError.Range<(double, double)>((a, b))).ToFin(),
                guard<Error>(angle.Length < double.Pi, () => new GeometryError.Range<ParameterSpan>(angle)).ToFin())
               .Apply(static (_, _) => unit).As()
           let weight = double.Cos(angle.Length / 2d)
           let start = Elliptic(a, b, angle.Start)
           let apex = Elliptic(a, b, angle.Start + angle.Length / 2d) / weight
           let end = Elliptic(a, b, angle.End)
           from finite in guard<Error>(weight is > 0d and < double.PositiveInfinity && start.IsFinite && apex.IsFinite && end.IsFinite,
               () => new GeometryError.Range<(double, double, ParameterSpan)>((a, b, angle))).ToFin()
           select new RationalQuadratic(start, apex, end, weight);

    private static Vector3D<double> Branch(double a, double b, double t) => new(a * double.Cosh(t), b * double.Sinh(t), 0d);

    private static Vector3D<double> Elliptic(double a, double b, double theta) {
        (double sine, double cosine) = double.SinCos(theta);
        return new(a * cosine, b * sine, 0d);
    }
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class HomogeneousGrid {
    private readonly Seq<Vector256<double>> _cells;
    public int Rows { get; }
    public int Columns { get; }
    public Matrix<double> this[int component] => Matrix<double>.Build.Dense(Rows, Columns, (row, column) => this[row, column][component]);
    public Vector256<double> this[int row, int column] => _cells.AsSpan().AsSpan2D(Rows, Columns)[row, column];

    public Option<Bounds> Bounds
        => _cells.ForAll(static cell => cell[3] is > 0d and < double.PositiveInfinity && double.IsFinite(cell[0]) && double.IsFinite(cell[1]) && double.IsFinite(cell[2]))
            ? _cells.Map(static cell => new Vector3D<double>(cell[0] / cell[3], cell[1] / cell[3], cell[2] / cell[3])).Strict() switch {
                var points when points.ForAll(static p => p.IsFinite)
                    => Some(points.Tail.Fold(Geometry.Bounds.Of(points[0], points[0]), static (box, point) => Geometry.Bounds.Of(box.Min.Lower(point), box.Max.Upper(point)))),
                _ => None,
            }
            : None;

    [MethodShape]
    public static Fin<HomogeneousGrid> Validated(Matrix<double> x, Matrix<double> y, Matrix<double> z, Matrix<double> w) {
        Seq<(int Rows, int Columns)> shapes = Seq(x, y, z, w).Map(static component => (component.RowCount, component.ColumnCount)).Strict();
        return from valid in guard<Error>(shapes.Distinct() is [( >= 2, >= 2)], () => new GeometryError.Shape<Seq<(int, int)>>(shapes)).ToFin()
               from fits in guard<Error>((long)x.RowCount * x.ColumnCount <= System.Array.MaxLength, () => new GeometryError.Cardinality<Seq<(int, int)>>(shapes)).ToFin()
               select new HomogeneousGrid(toSeq(
                   from row in Enumerable.Range(0, x.RowCount)
                   from column in Enumerable.Range(0, x.ColumnCount)
                   select Vector256.Create(x[row, column], y[row, column], z[row, column], w[row, column])).Strict(), x.RowCount, x.ColumnCount);
    }

    public Vector256<double> Evaluate(double s, double t) {
        int uDegree = Rows - 1;
        int vDegree = Columns - 1;
        using SpanOwner<double> scratch = SpanOwner<double>.Allocate(Rows + Columns + 4 * Columns + 4);
        Span<double> uWeights = scratch.Span[..Rows];
        Span<double> vWeights = scratch.Span.Slice(Rows, Columns);
        Span<double> acrossU = scratch.Span.Slice(Rows + Columns, 4 * Columns);
        Span<double> result = scratch.Span.Slice(Rows + Columns + 4 * Columns, 4);
        Basis.Fill(s, uDegree, uWeights);
        Basis.Fill(t, vDegree, vWeights);
        Basis.Contract(MemoryMarshal.Cast<Vector256<double>, double>(_cells.AsSpan()), 4 * Columns, uWeights, acrossU);
        Basis.Contract(acrossU, 4, vWeights, result);
        return Vector256.Create(result[0], result[1], result[2], result[3]);
    }

    public Option<Vector3D<double>> PointAt(double s, double t)
        => Evaluate(s, t) is var cell && cell[3] is not 0d && double.IsFinite(cell[3])
            && new Vector3D<double>(cell[0] / cell[3], cell[1] / cell[3], cell[2] / cell[3]) is { IsFinite: true } point
                ? Some(point)
                : None;

    public Option<(Vector3D<double> Point, Vector3D<double> Du, Vector3D<double> Dv)> SurfaceAt(double s, double t) {
        int uDegree = Rows - 1;
        int vDegree = Columns - 1;
        using SpanOwner<double> scratch = SpanOwner<double>.Allocate(2 * Rows + 2 * Columns + 8 * Columns + 12);
        Span<double> uWeights = scratch.Span[..Rows];
        Span<double> duWeights = scratch.Span.Slice(Rows, Rows);
        Span<double> vWeights = scratch.Span.Slice(2 * Rows, Columns);
        Span<double> dvWeights = scratch.Span.Slice(2 * Rows + Columns, Columns);
        Span<double> acrossU = scratch.Span.Slice(2 * Rows + 2 * Columns, 4 * Columns);
        Span<double> acrossDu = scratch.Span.Slice(2 * Rows + 6 * Columns, 4 * Columns);
        Span<double> value = scratch.Span.Slice(2 * Rows + 10 * Columns, 4);
        Span<double> partialU = scratch.Span.Slice(2 * Rows + 10 * Columns + 4, 4);
        Span<double> partialV = scratch.Span.Slice(2 * Rows + 10 * Columns + 8, 4);
        ReadOnlySpan<double> raw = MemoryMarshal.Cast<Vector256<double>, double>(_cells.AsSpan());
        Basis.Fill(s, uDegree, uWeights);
        Basis.FillDerivative(s, uDegree, duWeights);
        Basis.Fill(t, vDegree, vWeights);
        Basis.FillDerivative(t, vDegree, dvWeights);
        Basis.Contract(raw, 4 * Columns, uWeights, acrossU);
        Basis.Contract(raw, 4 * Columns, duWeights, acrossDu);
        Basis.Contract(acrossU, 4, vWeights, value);
        Basis.Contract(acrossDu, 4, vWeights, partialU);
        Basis.Contract(acrossU, 4, dvWeights, partialV);
        double w = value[3];
        Vector3D<double> point = new(value[0] / w, value[1] / w, value[2] / w);
        Vector3D<double> du = (new Vector3D<double>(partialU[0], partialU[1], partialU[2]) - partialU[3] * point) / w;
        Vector3D<double> dv = (new Vector3D<double>(partialV[0], partialV[1], partialV[2]) - partialV[3] * point) / w;
        return w is not 0d && double.IsFinite(w) && point.IsFinite && du.IsFinite && dv.IsFinite
            ? Some((point, du, dv))
            : None;
    }

    public HomogeneousGrid Bernstein(ParameterSpan u, ParameterSpan v) {
        Vector256<double>[] output = [.. _cells];
        using SpanOwner<Vector256<double>> transposed = SpanOwner<Vector256<double>>.Allocate(Rows * Columns);
        using SpanOwner<double> constantScratch = SpanOwner<double>.Allocate(4 * int.Max(Rows, Columns));
        Span2D<Vector256<double>> upright = new(output, Rows, Columns);
        Span2D<Vector256<double>> flipped = transposed.Span.AsSpan2D(Columns, Rows);
        TransformDegrees(upright, constantScratch.Span[..(4 * Columns)], u, 1, Rows - 1);
        TransposeRange(upright, flipped, 0, Columns);
        TransformDegrees(flipped, constantScratch.Span[..(4 * Rows)], v, 1, Columns - 1);
        TransposeRange(flipped, upright, 0, Rows);
        return new(toSeq(output), Rows, Columns);
    }

    private static void TransformDegrees(Span2D<Vector256<double>> grid, Span<double> constantRow, ParameterSpan span, int start, int count) {
        switch (count) {
            case <= 0:
                return;
            case 1:
                int first = grid.Height - start - 1;
                Span<double> firstRow = MemoryMarshal.Cast<Vector256<double>, double>(grid.GetRowSpan(first));
                firstRow.CopyTo(constantRow);
                Span<double> nextRow = MemoryMarshal.Cast<Vector256<double>, double>(grid.GetRowSpan(first + 1));
                TensorPrimitives.MultiplyAdd(nextRow, span.Start, constantRow, firstRow);
                double inverse = 1d / start;
                TransformPlaces(grid, constantRow, first, span.Start * inverse, span.End * inverse, start, 1, start - 1);
                Span<double> lastRow = MemoryMarshal.Cast<Vector256<double>, double>(grid.GetRowSpan(grid.Height - 1));
                TensorPrimitives.MultiplyAdd(lastRow, span.End, constantRow, lastRow);
                return;
            default:
                int half = count / 2;
                TransformDegrees(grid, constantRow, span, start, half);
                TransformDegrees(grid, constantRow, span, start + half, count - half);
                return;
        }
    }

    private static void TransformPlaces(
        Span2D<Vector256<double>> grid, ReadOnlySpan<double> constantRow, int first,
        double startUnit, double endUnit, int degree, int start, int count) {
        switch (count) {
            case <= 0:
                return;
            case 1:
                Span<double> current = MemoryMarshal.Cast<Vector256<double>, double>(grid.GetRowSpan(first + start));
                ReadOnlySpan<double> following = MemoryMarshal.Cast<Vector256<double>, double>(grid.GetRowSpan(first + start + 1));
                TensorPrimitives.Multiply(current, endUnit * start, current);
                TensorPrimitives.MultiplyAdd(following, startUnit * (degree - start), current, current);
                TensorPrimitives.Add(current, constantRow, current);
                return;
            default:
                int half = count / 2;
                TransformPlaces(grid, constantRow, first, startUnit, endUnit, degree, start, half);
                TransformPlaces(grid, constantRow, first, startUnit, endUnit, degree, start + half, count - half);
                return;
        }
    }

    private static void TransposeRange(ReadOnlySpan2D<Vector256<double>> source, Span2D<Vector256<double>> destination, int start, int count) {
        switch (count) {
            case <= 0:
                return;
            case 1:
                source.GetColumn(start).CopyTo(destination.GetRowSpan(start));
                return;
            default:
                int half = count / 2;
                TransposeRange(source, destination, start, half);
                TransposeRange(source, destination, start + half, count - half);
                return;
        }
    }
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class BezierVolume {
    public int UDegree { get; }
    public int VDegree { get; }
    public int WDegree { get; }
    public Seq<Vector3D<double>> Controls { get; }

    public Vector3D<double> this[int u, int v, int w] => Controls.AsSpan().AsSpan2D(WDegree + 1, (VDegree + 1) * (UDegree + 1)).GetRowSpan(w).AsSpan2D(VDegree + 1, UDegree + 1)[v, u];

    public Bounds Bounds {
        get {
            (Vector3D<double> min, Vector3D<double> max) = Controls.Tail.Fold(
                (Min: Controls[0], Max: Controls[0]),
                static (box, point) => (box.Min.Lower(point), box.Max.Upper(point)));
            return Geometry.Bounds.Of(min, max);
        }
    }

    public Vector3D<double> At(Vector3D<double> uvw) {
        int line = UDegree + 1;
        int sheet = line * (VDegree + 1);
        int scratchCount = sheet + line + 1;
        using SpanOwner<Vector3D<double>> rented = scratchCount > 64 ? SpanOwner<Vector3D<double>>.Allocate(scratchCount) : SpanOwner<Vector3D<double>>.Empty;
        Span<Vector3D<double>> scratch = scratchCount > 64 ? rented.Span : stackalloc Vector3D<double>[scratchCount];
        int maxWeights = int.Max(UDegree, int.Max(VDegree, WDegree)) + 1;
        using SpanOwner<double> rentedWeights = maxWeights > 32 ? SpanOwner<double>.Allocate(maxWeights) : SpanOwner<double>.Empty;
        Span<double> weights = maxWeights > 32 ? rentedWeights.Span : stackalloc double[maxWeights];
        ReadOnlySpan<Vector3D<double>> acrossW = Blended(Controls.AsSpan(), uvw.Z, WDegree, weights[..(WDegree + 1)], scratch[..sheet]);
        ReadOnlySpan<Vector3D<double>> acrossV = Blended(acrossW, uvw.Y, VDegree, weights[..(VDegree + 1)], scratch.Slice(sheet, line));
        return Blended(acrossV, uvw.X, UDegree, weights[..(UDegree + 1)], scratch[^1..])[0];
    }

    public (Vector3D<double> Point, Vector3D<double> Du, Vector3D<double> Dv, Vector3D<double> Dw) Evaluate(Vector3D<double> uvw) {
        int line = UDegree + 1;
        int sheet = line * (VDegree + 1);
        using SpanOwner<Vector3D<double>> scratch = SpanOwner<Vector3D<double>>.Allocate(2 * sheet + 3 * line + 4);
        using SpanOwner<double> weights = SpanOwner<double>.Allocate(2 * (UDegree + 1) + 2 * (VDegree + 1) + 2 * (WDegree + 1));
        int uLen = UDegree + 1;
        int vLen = VDegree + 1;
        int wLen = WDegree + 1;
        Span<double> uW = weights.Span[..uLen];
        Span<double> duW = weights.Span.Slice(uLen, uLen);
        Span<double> vW = weights.Span.Slice(2 * uLen, vLen);
        Span<double> dvW = weights.Span.Slice(2 * uLen + vLen, vLen);
        Span<double> wW = weights.Span.Slice(2 * uLen + 2 * vLen, wLen);
        Span<double> dwW = weights.Span.Slice(2 * uLen + 2 * vLen + wLen, wLen);
        Basis.Fill(uvw.X, UDegree, uW);
        Basis.FillDerivative(uvw.X, UDegree, duW);
        Basis.Fill(uvw.Y, VDegree, vW);
        Basis.FillDerivative(uvw.Y, VDegree, dvW);
        Basis.Fill(uvw.Z, WDegree, wW);
        Basis.FillDerivative(uvw.Z, WDegree, dwW);
        ReadOnlySpan<double> raw = MemoryMarshal.Cast<Vector3D<double>, double>(Controls.AsSpan());
        Span<Vector3D<double>> acrossW = scratch.Span[..sheet];
        Span<Vector3D<double>> acrossDw = scratch.Span.Slice(sheet, sheet);
        Span<Vector3D<double>> acrossV = scratch.Span.Slice(2 * sheet, line);
        Span<Vector3D<double>> acrossDv = scratch.Span.Slice(2 * sheet + line, line);
        Span<Vector3D<double>> acrossDwV = scratch.Span.Slice(2 * sheet + 2 * line, line);
        Span<Vector3D<double>> results = scratch.Span.Slice(2 * sheet + 3 * line, 4);
        Basis.Contract(raw, 3 * sheet, wW, MemoryMarshal.Cast<Vector3D<double>, double>(acrossW));
        Basis.Contract(raw, 3 * sheet, dwW, MemoryMarshal.Cast<Vector3D<double>, double>(acrossDw));
        Basis.Contract(MemoryMarshal.Cast<Vector3D<double>, double>(acrossW), 3 * line, vW, MemoryMarshal.Cast<Vector3D<double>, double>(acrossV));
        Basis.Contract(MemoryMarshal.Cast<Vector3D<double>, double>(acrossW), 3 * line, dvW, MemoryMarshal.Cast<Vector3D<double>, double>(acrossDv));
        Basis.Contract(MemoryMarshal.Cast<Vector3D<double>, double>(acrossDw), 3 * line, vW, MemoryMarshal.Cast<Vector3D<double>, double>(acrossDwV));
        Basis.Contract(MemoryMarshal.Cast<Vector3D<double>, double>(acrossV), 3, uW, MemoryMarshal.Cast<Vector3D<double>, double>(results[..1]));
        Basis.Contract(MemoryMarshal.Cast<Vector3D<double>, double>(acrossV), 3, duW, MemoryMarshal.Cast<Vector3D<double>, double>(results.Slice(1, 1)));
        Basis.Contract(MemoryMarshal.Cast<Vector3D<double>, double>(acrossDv), 3, uW, MemoryMarshal.Cast<Vector3D<double>, double>(results.Slice(2, 1)));
        Basis.Contract(MemoryMarshal.Cast<Vector3D<double>, double>(acrossDwV), 3, uW, MemoryMarshal.Cast<Vector3D<double>, double>(results.Slice(3, 1)));
        return (results[0], results[1], results[2], results[3]);
    }

    public Fin<Unit> AtMany(ReadOnlySpan<Vector3D<double>> parameters, Span<Vector3D<double>> destination) {
        int line = UDegree + 1;
        int sheet = line * (VDegree + 1);
        int scratchCount = sheet + line + 1;
        int maxWeights = int.Max(UDegree, int.Max(VDegree, WDegree)) + 1;
        switch (parameters.Length == destination.Length) {
            case false:
                return new GeometryError.Cardinality<(int, int)>((parameters.Length, destination.Length));
            case true:
                using (SpanOwner<Vector3D<double>> scratch = SpanOwner<Vector3D<double>>.Allocate(scratchCount))
                using (SpanOwner<double> weights = SpanOwner<double>.Allocate(maxWeights))
                    EvaluateRange(parameters, destination, scratch.Span, weights.Span, sheet, line, 0, parameters.Length);

                return unit;
        }
    }

    private void EvaluateRange(
        ReadOnlySpan<Vector3D<double>> parameters, Span<Vector3D<double>> destination,
        Span<Vector3D<double>> scratch, Span<double> weights, int sheet, int line, int start, int count) {
        switch (count) {
            case <= 0:
                return;
            case 1:
                Vector3D<double> uvw = parameters[start];
                ReadOnlySpan<Vector3D<double>> acrossW = Blended(Controls.AsSpan(), uvw.Z, WDegree, weights[..(WDegree + 1)], scratch[..sheet]);
                ReadOnlySpan<Vector3D<double>> acrossV = Blended(acrossW, uvw.Y, VDegree, weights[..(VDegree + 1)], scratch.Slice(sheet, line));
                destination[start] = Blended(acrossV, uvw.X, UDegree, weights[..(UDegree + 1)], scratch[^1..])[0];
                return;
            default:
                int half = count / 2;
                EvaluateRange(parameters, destination, scratch, weights, sheet, line, start, half);
                EvaluateRange(parameters, destination, scratch, weights, sheet, line, start + half, count - half);
                return;
        }
    }

    [MethodShape]
    public static Fin<BezierVolume> Validated(int uDegree, int vDegree, int wDegree, Seq<Vector3D<double>> controls)
        => (guard<Error>((uDegree, vDegree, wDegree) is ( >= 1, >= 1, >= 1), () => new GeometryError.Range<(int, int, int)>((uDegree, vDegree, wDegree))).ToFin(),
            guard<Error>(controls.Count == ((Int128)uDegree + 1) * (vDegree + 1L) * (wDegree + 1L), () => new GeometryError.Cardinality<int>(controls.Count)).ToFin(),
            guard<Error>(controls.ForAll(static point => point.IsFinite), () => new GeometryError.Range<Seq<Vector3D<double>>>(controls)).ToFin())
            .Apply((_, _, _) => new BezierVolume(uDegree, vDegree, wDegree, controls.Strict())).As();

    private static ReadOnlySpan<Vector3D<double>> Blended(
        ReadOnlySpan<Vector3D<double>> values, double t, int degree, Span<double> weights, Span<Vector3D<double>> destination) {
        int width = destination.Length;
        switch (t) {
            case 0d:
                values[..width].CopyTo(destination);
                return destination;
            case 1d:
                values.Slice(degree * width, width).CopyTo(destination);
                return destination;
            default:
                Basis.Fill(t, degree, weights);
                Basis.Contract(MemoryMarshal.Cast<Vector3D<double>, double>(values), 3 * width, weights, MemoryMarshal.Cast<Vector3D<double>, double>(destination));
                return destination;
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Basis {
    public static void Fill(double t, int degree, Span<double> weights) {
        switch ((t, degree <= 24 && double.IsFinite(t))) {
            case (0d, _):
                weights.Clear();
                weights[0] = 1d;
                return;
            case (1d, _):
                weights.Clear();
                weights[degree] = 1d;
                return;
            case (_, true):
                Span<double> scratch = stackalloc double[degree + 1];
                scratch[0] = 1d;
                Advance(scratch, weights, 1, degree, 1d - t, t);
                return;
            default:
                double outside = double.Max(-t, t - 1d);
                double mass = 1d + 2d * double.Max(outside, 0d);
                FillLarge(weights, 0, degree + 1, t, degree, outside, outside / mass, degree * double.Log(mass));
                return;
        }
    }

    public static void FillDerivative(double t, int degree, Span<double> weights) {
        switch (degree) {
            case 1:
                weights[0] = -1d;
                weights[1] = 1d;
                return;
            default:
                using SpanOwner<double> rented = degree > 32 ? SpanOwner<double>.Allocate(degree) : SpanOwner<double>.Empty;
                Span<double> lower = degree > 32 ? rented.Span : stackalloc double[degree];
                Fill(t, degree - 1, lower);
                weights[0] = -degree * lower[0];
                TensorPrimitives.Subtract(lower[..(degree - 1)], lower[1..], weights[1..degree]);
                TensorPrimitives.Multiply(weights[1..degree], degree, weights[1..degree]);
                weights[degree] = degree * lower[degree - 1];
                return;
        }
    }

    public static void Contract(ReadOnlySpan<double> rows, int width, ReadOnlySpan<double> weights, Span<double> destination) {
        destination.Clear();
        Accumulate(rows, width, weights, 0, weights.Length, destination);
    }

    private static void Advance(Span<double> source, Span<double> destination, int step, int degree, double complement, double t) {
        switch ((step > degree, int.IsEvenInteger(degree))) {
            case (true, true):
                source.CopyTo(destination);
                return;
            case (true, false):
                return;
            default:
                destination[0] = complement * source[0];
                TensorPrimitives.Multiply(source[1..step], complement, destination[1..step]);
                TensorPrimitives.MultiplyAdd(source[..(step - 1)], t, destination[1..step], destination[1..step]);
                destination[step] = t * source[step - 1];
                Advance(destination, source, step + 1, degree, complement, t);
                return;
        }
    }

    private static void FillLarge(Span<double> weights, int start, int count, double t, int degree, double outside, double probability, double logScale) {
        switch (count) {
            case <= 0:
                return;
            case 1:
                int negative = t < 0d ? start : degree - start;
                weights[start] = outside switch {
                    <= 0d => Binomial.PMF(t, degree, start),
                    _ when double.IsFinite(probability) => double.CopySign(double.Exp(Binomial.PMFLn(probability, degree, negative) + logScale), int.IsEvenInteger(negative) ? 1d : -1d),
                    _ => double.NaN,
                };
                return;
            default:
                int half = count / 2;
                FillLarge(weights, start, half, t, degree, outside, probability, logScale);
                FillLarge(weights, start + half, count - half, t, degree, outside, probability, logScale);
                return;
        }
    }

    private static void Accumulate(ReadOnlySpan<double> rows, int width, ReadOnlySpan<double> weights, int start, int count, Span<double> destination) {
        switch (count) {
            case <= 0:
                return;
            case 1:
                switch (weights[start]) {
                    case 0d:
                        return;
                    case var weight:
                        TensorPrimitives.MultiplyAdd(rows.Slice(start * width, width), weight, destination, destination);
                        return;
                }

            default:
                int half = count / 2;
                Accumulate(rows, width, weights, start, half, destination);
                Accumulate(rows, width, weights, start + half, count - half, destination);
                return;
        }
    }
}
