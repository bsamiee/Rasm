using System.Numerics;
using System.Runtime.Intrinsics;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Splines;

namespace Rasm.Geometry.Paths;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CurveSegments {
    private const double Beside = 1e-9d;
    private const double Roundoff = 1e-12d;
    private const int Halvings = 16;

    public static Seq<VectorSegment> Of(ArcChain chain)
        => chain.Arcs.Bind(static arc => {
            double turns = double.Abs(arc.Sweep) / double.Pi;
            int pieces = turns <= 1.5d ? 1 : (int)double.Ceiling(turns);
            return toSeq(Enumerable.Range(1, pieces)).Map<VectorSegment>(piece
                => new VectorSegment.Arc(arc.Radius, arc.Radius, 0d, Large: turns / pieces > 1d, Sweep: arc.Sweep > 0d, arc.At((double)piece / pieces)));
        }).Strict();

    public static Seq<VectorSegment> Of(Seq<(Complex From, Complex To, Option<CircularArc> Arc)> ring)
        => ring.Map(static side => side.Arc.Match<VectorSegment>(
            Some: arc => new VectorSegment.Arc(arc.Radius, arc.Radius, 0d, Large: double.Abs(arc.Sweep) > double.Pi, Sweep: arc.Sweep > 0d, side.To),
            None: () => new VectorSegment.Line(side.To))).Strict();

    public static Fin<Seq<VectorSegment>> Of(ParametricCurve curve, double tolerance)
        => curve switch {
            ParametricCurve.Joined { Pieces: var pieces } => pieces.Traverse(piece => Of(piece, tolerance).Map(made => (Start: piece.At(piece.Domain.Start).Planar, Made: made))).As()
                .Map(made => made.Fold(Seq<VectorSegment>(), (held, next) => held.Last.Exists(prior => Complex.Abs(prior.End - next.Start) > tolerance)
                    ? held.Add(new VectorSegment.Line(next.Start)) + next.Made : held + next.Made).Strict()),
            ParametricCurve.Transformed { Curve: ParametricCurve.Spline { Net: var net }, Map: var map } => Spanned(curve, net.Transformed(map), tolerance),
            ParametricCurve.Spline { Net: var net } => Spanned(curve, net, tolerance),
            ParametricCurve.Harmonic or ParametricCurve.Trochoid or ParametricCurve.Superformula or ParametricCurve.Intrinsic or ParametricCurve.Function
                or ParametricCurve.Offset or ParametricCurve.Transformed or ParametricCurve.Trimmed => curve.Joins.Zip(curve.Joins.Tail).Bind(panel => Fitted(curve, panel.First, panel.Second, tolerance)).Strict(),
        };

    // --- [SPLINES]

    private static Fin<Seq<VectorSegment>> Spanned(ParametricCurve curve, ControlNet net, double tolerance) {
        (int degree, Seq<double> joins) = (net.Axes[0].Degree, curve.Joins);
        bool clamped = net.Axes[0].Knots[0] == joins[0] && net.Axes[0].Knots[^1] == joins[^1];
        return joins.Tail.Init.FoldM(net, (held, at) => held.Refined(0, at, degree - held.Axes[0].Multiplicity(at))).As()
            .Map(split => joins.Zip(joins.Tail).Map((panel, span) => (clamped ? Exact(split.Controls.Skip(span * degree).Take(degree + 1).Strict()) : None)
                .Match(Some: static exact => Seq(exact), None: () => Fitted(curve, panel.First, panel.Second, tolerance))).Flatten().Strict());
    }

    private static Option<VectorSegment> Exact(Seq<Vector256<double>> controls) {
        return controls switch {
            [var first, var last] when first[3] * last[3] > 0d => new VectorSegment.Line(At(last)),
            [var first, var middle, var last] when first[3] * last[3] > 0d => Conic(first, middle, last),
            [var first, var start, var end, var last] when start[3] == first[3] && end[3] == first[3] && last[3] == first[3] => new VectorSegment.Cubic(At(start), At(end), At(last)),
            _ => None,
        };

        static Complex At(Vector256<double> control) => new(control[0] / control[3], control[1] / control[3]);
    }

    private static Option<VectorSegment> Conic(Vector256<double> first, Vector256<double> middle, Vector256<double> last) {
        double scale = double.CopySign(double.Sqrt(first[3] * last[3]), first[3]);
        double weight = middle[3] / scale;
        (Complex start, Complex end) = (new(first[0] / first[3], first[1] / first[3]), new(last[0] / last[3], last[1] / last[3]));
        Complex control = new(middle[0] / scale, middle[1] / scale);
        double opening = (1d - weight) * (1d + weight);
        return double.Abs(weight - 1d) <= Roundoff ? new VectorSegment.Quadratic(control / weight, end) : opening > 0d ? Elliptical() : None;

        Option<VectorSegment> Elliptical() {
            (Complex x, Complex y) = ((control - weight * (start + end) / 2d) / opening, (end - start) / (2d * double.Sqrt(opening)));
            (Complex turning, Complex mirroring) = ((x - Complex.ImaginaryOne * y) / 2d, (x + Complex.ImaginaryOne * y) / 2d);
            (double turned, double mirrored) = (Complex.Abs(turning), Complex.Abs(mirroring));
            double longer = turned + mirrored;
            VectorSegment.Arc arc = new VectorSegment.Arc(1d, 1d, 0d, Large: weight < 0d, Sweep: true, end).Transformed(
                turned <= Roundoff * longer ? Complex.Zero : turning, mirrored <= Roundoff * longer ? Complex.Zero : mirroring, end);
            return double.Abs(turned - mirrored) > Roundoff * longer
                ? arc with { RotationDegrees = arc.RadiusX == arc.RadiusY ? 0d : arc.RotationDegrees } : None;
        }
    }

    // --- [FITS]

    private static Seq<VectorSegment> Fitted(ParametricCurve curve, double from, double to, double tolerance) {
        return Halved(Entered(from, double.Lerp(from, to, Beside)), Entered(to, double.Lerp(to, from, Beside)), Halvings);

        CurvePoint Entered(double at, double inside) => curve.Evaluate(inside) with { Parameter = at, Position = curve.At(at) };

        Seq<VectorSegment> Halved(CurvePoint first, CurvePoint last, int halvings) {
            double third = (last.Parameter - first.Parameter) / 3d;
            (Complex start, Complex end) = (first.Position.Planar, last.Position.Planar);
            (Complex leaving, Complex arriving) = (start + third * first.Velocity.Planar, end - third * last.Velocity.Planar);
            CurvePoint middle = curve.Evaluate(double.Lerp(first.Parameter, last.Parameter, 0.5d));
            bool close = Near(0.5d, middle.Position.Planar)
                && Seq(0.25d, 0.75d).ForAll(share => Near(share, curve.At(double.Lerp(first.Parameter, last.Parameter, share)).Planar));
            return (close, halvings) switch {
                (true, _) => [new VectorSegment.Cubic(leaving, arriving, end)],
                (false, 0) => [new VectorSegment.Line(end)],
                (false, _) => Halved(first, middle, halvings - 1) + Halved(middle, last, halvings - 1),
            };

            bool Near(double share, Complex drawn) {
                double rest = 1d - share;
                Complex at = rest * rest * (rest * start + 3d * share * leaving) + share * share * (3d * rest * arriving + share * end);
                return Complex.Abs(at - drawn) <= tolerance;
            }
        }
    }
}
