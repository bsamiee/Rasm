using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial record AnalyticCurve {
    public Seq<double> Joins { get; }

    private AnalyticCurve(Seq<double> joins) => Joins = joins;

    public abstract Vector3D<double> At(double t);
    public abstract Vector3D<double> Derivative(double t);
    public abstract Vector3D<double> SecondDerivative(double t);

    public double Speed(double t) => Derivative(t).Norm;

    public Option<Vector3D<double>> Tangent(double t)
        => Derivative(t) is var velocity && velocity.Norm is > 0d and < double.PositiveInfinity and var speed
            ? Some(velocity / speed)
            : None;

    public virtual double CurvatureAt(double t) => CurveSampling.Curvature(Derivative(t), SecondDerivative(t));

    public virtual double ArcLength(ParameterSpan span, double relativeAccuracy = 1e-10d) {
        Seq<double> stops = span.Start.Cons(Joins.Filter(join => join > span.Start && join < span.End)).Add(span.End).Strict();
        return stops.Zip(stops.Tail).Sum(panel => Integrate.GaussKronrod(Speed, panel.First, panel.Second, relativeAccuracy));
    }

    public double TotalLength(double relativeAccuracy = 1e-10d)
        => ParameterSpan.Validated(Joins[0], Joins[^1]).Map(span => ArcLength(span, relativeAccuracy)).IfFail(0d);

    public Fin<Seq<(double Parameter, Vector3D<double> Point, Vector3D<double> Derivative)>> Sample(
        double chordTolerance, double angularTolerance = double.Pi / 12d, int maxDepth = 12) {
        double cosLimit = double.Cos(angularTolerance);
        (double Parameter, Vector3D<double> Point, Vector3D<double> Derivative) Read(double t) => (t, At(t), Derivative(t));
        bool Aligned(Vector3D<double> a, Vector3D<double> b)
            => (a.Norm, b.Norm) switch {
                ( > 0d and < double.PositiveInfinity and var x, > 0d and < double.PositiveInfinity and var y) => (a / x).Dot(b / y) >= cosLimit,
                _ => true,
            };

        return (CurveSampling.Tolerance(chordTolerance, maxDepth, minimumDepth: 1),
            guard<Error>(angularTolerance is > 0d and <= double.Pi, () => new GeometryReason.Range<double>(angularTolerance)).ToFin())
            .Apply(static (_, _) => unit).As()
            .Map(_ => {
                Seq<(double Parameter, Vector3D<double> Point, Vector3D<double> Derivative)> ends = Joins.Map(Read).Strict();
                return ends[0].Cons(ends.Zip(ends.Tail).Bind(panel => CurveSampling.Ends(panel, panel.First.Parameter, panel.Second.Parameter, maxDepth,
                    (segment, depth) => {
                        (double at, Vector3D<double> point, Vector3D<double> derivative) =
                            Read(double.Lerp(segment.First.Parameter, segment.Second.Parameter, 0.5d));
                        bool narrow = CurveSampling.ChordDistance(point, segment.First.Point, segment.Second.Point) <= chordTolerance
                            && Aligned(segment.First.Derivative, derivative) && Aligned(derivative, segment.Second.Derivative)
                            && (maxDepth - depth >= 2 || (segment.First.Point - segment.Second.Point).Norm > chordTolerance);
                        return narrow ? None : Some(((segment.First, (at, point, derivative)), ((at, point, derivative), segment.Second)));
                    },
                    static (segment, _, _) => segment.Second))).Strict();
            });
    }

    private static Vector3D<double> Planar(Complex point) => new(point.Real, point.Imaginary, 0d);
}
