using System.Numerics;
using System.Runtime.CompilerServices;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Curves;

namespace Arches.Modeling.Profiles;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record ProfileLine {
    public sealed record Struck(ArcChain Half, Option<Complex> TangentEnd = default) : ProfileLine {
        private readonly double _straight = TangentEnd.Map(end => Complex.Abs(end - Half.End)).IfNone(0d);

        public ArcChain Half { get; } = Half;

        public Option<Complex> TangentEnd { get; } = TangentEnd;

        public Option<Func<Conditions, Rhino.Geometry.Plane, double, IO<Curve>>> Form { get; init; }

        private readonly Lazy<Option<Fin<ArcChain>>> _whole =
            new(() => TangentEnd.IsNone ? Some(Opposite(Half).Bind(Half.Joined)) : None);

        public override double Length => Half.Length + _straight;

        public override Seq<CircularArc> Arcs => Half.Arcs;

        public override Seq<double> Stations => Half.Stations.Map(station => station * ArcShare).Filter(static station => station < 1d);

        public Option<Fin<ArcChain>> Whole => _whole.Value;

        private double ArcShare => Half.Length / Length;

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) {
            double arcShare = ArcShare;
            return (share > arcShare ? TangentEnd : None).Match<(Complex Point, Complex Tangent, Option<int> Arc)>(
                Some: end => (end + (Half.End - end) * ((1d - share) / (1d - arcShare)), (end - Half.End) / _straight, None),
                None: () => {
                    (Complex point, Complex tangent, int arc) = Half.At(share / arcShare);
                    return (point, tangent, Some(arc));
                });
        }

        public override IO<Curve> Drawn(Conditions conditions, Rhino.Geometry.Plane frame, double span)
            => Form.Match(make => make(conditions, frame, span), () => Whole.Match(
                Some: whole => IO.lift(whole).Bind(chain => new CurveForm.Placed(chain) { Scale = span }.Single(conditions, frame)),
                None: () => Joined(conditions, frame, span)));

        private IO<Curve> Joined(Conditions conditions, Rhino.Geometry.Plane frame, double span)
            => (from near in Scopes.Acquired(new CurveForm.Placed(Half) { Scale = span }.Single(conditions, frame))
                from far in IO.lift(Opposite(Half)).Bind(chain => Scopes.Acquired(new CurveForm.Placed(chain) { Scale = span }.Single(conditions, frame)))
                from crown in Scopes.Acquired(Calls.Of<Curve>(() => new LineCurve(near.PointAtEnd, far.PointAtStart)))
                from joined in new CurveCombination.Joined { PreserveDirection = true }.Single(conditions, [near, crown, far])
                select joined).Bracket();

        private static Fin<ArcChain> Opposite(ArcChain half) => half.Mirrored(Complex.Zero, Complex.ImaginaryOne).Map(static mirror => mirror.Reversed());
    }

    public sealed record Traced(
        double Length, Func<double, (Complex Point, Complex Tangent)> AtLength,
        Func<Conditions, Rhino.Geometry.Plane, double, IO<Curve>> Form) : ProfileLine {
        public override double Length { get; } = Length;

        public static Traced Measured(
            Func<double, (Complex Point, Complex Tangent)> at,
            Func<Conditions, Rhino.Geometry.Plane, double, IO<Curve>> form,
            Func<double, double, double>? measure = null) {
            double Speed(double along) => Complex.Abs(at(along).Tangent);
            double Between(double first, double last) => measure?.Invoke(first, last) ?? Integrate.GaussKronrod(Speed, first, last);
            Lazy<(double[] Positions, double[] Lengths, CubicSpline Station)> sample = new(() => {
                double[] positions = Generate.LinearSpaced(33, 0d, 1d);
                Seq<double> points = toSeq(positions);
                double[] lengths = [.. points.Zip(points.Tail).Scan(0d, (length, pair) => length + Between(pair.First, pair.Second))];
                return (positions, lengths, CubicSpline.InterpolatePchipSorted(lengths, positions));
            });
            double total = measure?.Invoke(0d, 1d) ?? sample.Value.Lengths[^1];
            return new(total, share => at(share switch {
                <= 0d => 0d,
                >= 1d => 1d,
                _ => Located(share * total),
            }), form);

            double Located(double target) {
                (double[] positions, double[] lengths, CubicSpline station) = sample.Value;
                int index = System.Array.BinarySearch(lengths, target);
                return index >= 0 ? positions[index] : ~index == positions.Length ? 1d : Inverted(~index);

                double Inverted(int high) {
                    (double first, double last, double length) = (positions[high - 1], positions[high], target - lengths[high - 1]);
                    double Difference(double guess) => Between(first, guess) - length;
                    double Corrected(double guess) => double.Clamp(guess - Difference(guess) / Speed(guess), first, last);
                    double estimate = Corrected(Corrected(station.Interpolate(target)));
                    return double.Abs(Difference(estimate)) <= 1e-13 * total
                        ? estimate
                        : Brent.FindRoot(guess => Difference(guess) / total, first, last, accuracy: 1e-13);
                }
            }
        }

        private protected override (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share) {
            (Complex point, Complex tangent) = AtLength(share);
            return (point, tangent / Complex.Abs(tangent), None);
        }

        public override IO<Curve> Drawn(Conditions conditions, Rhino.Geometry.Plane frame, double span)
            => Form(conditions, frame, span);
    }

    public abstract double Length { get; }

    private static readonly ConditionalWeakTable<ProfileLine, Lazy<Seq<Complex>>> s_outlines = [];

    public virtual Seq<CircularArc> Arcs => [];

    public virtual Seq<double> Stations => [];

    public abstract IO<Curve> Drawn(Conditions conditions, Rhino.Geometry.Plane frame, double span);

    private protected abstract (Complex Point, Complex Tangent, Option<int> Arc) HalfAt(double share);

    public (Complex Point, Complex Outward, Option<int> Arc) Bed(double along) {
        bool left = along <= 1d;
        (Complex point, Complex tangent, Option<int> arc) = HalfAt(left ? along : 2d - along);
        return (left ? point : -Complex.Conjugate(point), Complex.ImaginaryOne * (left ? tangent : Complex.Conjugate(tangent)), arc);
    }

    public Complex At(double along) => Bed(along).Point;

    public Complex Outward(double along) => Bed(along).Outward;

    public static Seq<double> Sampling(double from, double to, params Seq<ProfileLine> profiles) {
        int count = int.Max(2, (int)double.Ceiling(double.Abs(to - from) * 72d)) + 1;
        double direction = double.CopySign(1d, to - from);
        double step = (to - from) / (count - 1);
        Seq<double> stations = profiles.Bind(static profile => {
            Seq<double> cuts = profile.Stations.Add(1d);
            return cuts + 0d.Cons(cuts).Zip(cuts, static (start, end) => (start + end) / 2d);
        });
        return toSeq(Generate.LinearSpaced(count, from, to)
            .Concat(stations.Add(1d).Concat(stations.Map(static station => 2d - station))
                .Where(station => direction * from < direction * station && direction * station < direction * to
                    && double.Abs(double.Ieee754Remainder(station - from, step)) > ArchProfile.Tolerance))
            .Distinct().OrderBy(station => direction * station)).Strict();
    }

    public Seq<Complex> Sampled(double from = 0d, double to = 2d)
        => (from, to) is (0d, 2d)
            ? s_outlines.GetValue(this, static line => new(() => Sampling(0d, 2d, line).Map(line.At).Strict())).Value
            : Sampling(from, to, this).Map(At).Strict();
}
