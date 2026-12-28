using MathNet.Numerics.RootFinding;
using Rasm.RhinoCommon.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CurveBays(Seq<Option<double>> Widths, Seq<double> Piers) {
    private const int Tries = 100;

    private Seq<double> Stated => (Piers.Take(Widths.Count - 1) + Widths.Somes()).Strict();

    private int Sharing => Widths.Count(static width => width.IsNone);

    public Fin<Seq<Line>> On(Curve curve) {
        Line ends = new(curve.PointAtStart, curve.PointAtEnd);
        return Widths switch {
            [] => Fault.Of(RhinoReason.OutOfRange, Widths.Count),
            [var only] => Fault.Unless(ends.Length > RhinoMath.ZeroTolerance && only.ForAll(width => double.Abs(width - ends.Length) <= width * RhinoMath.SqrtEpsilon),
                RhinoReason.OutOfRange, ends.Length).Map(_ => Seq(ends)),
            _ when curve.TryGetArc(out Arc circle) => Around(circle),
            _ => from shared in Sharing > 0
                     ? Shared((curve.GetLength() - Stated.Sum(static length => length)) / Sharing).Bind(widest => Fitted(curve, widest)) : 0d
                 let steps = Steps(shared)
                 from stations in Walked(curve, steps, 4d * steps.Count * RhinoMath.SqrtEpsilon)
                 from opened in Opened(steps, stations.Map(curve.PointAt).Strict())
                 select opened,
        };
    }

    private Seq<(double Length, bool Open)> Steps(double shared)
        => Widths.Map((width, bay) => Seq((Length: width.IfNone(shared), Open: true), (Length: bay == Widths.Count - 1 ? 0d : Piers.At(bay).IfNone(0d), Open: false))).Flatten()
            .Filter(static step => step.Length > 0d).Strict();

    private static Fin<double> Shared(double width) => Fault.Unless(width is > RhinoMath.ZeroTolerance and < double.PositiveInfinity, RhinoReason.OutOfRange, width).Map(_ => width);

    private static Fin<Seq<Line>> Opened(Seq<(double Length, bool Open)> steps, Seq<Point3d> edges)
        => Fault.Unless(edges.Count > steps.Count, RhinoReason.OutOfRange, steps.Count).Map(_ => steps.Map(static (step, index) => (step.Open, Index: index))
            .Filter(static row => row.Open).Map(row => new Line(edges[row.Index], edges[row.Index + 1])).Strict());

    // --- [ARCS]

    private Fin<Seq<Line>> Around(Arc circle) {
        return from stated in Stated.Traverse(Turn).As()
               from shared in Sharing > 0
                   ? Shared(2d * circle.Radius * double.Sin((circle.Angle - stated.Sum(static turn => turn)) / (2d * Sharing))) : 0d
               let steps = Steps(shared)
               from turns in steps.Traverse(step => Turn(step.Length)).As()
               let edges = turns.Scan(0d, static (at, turn) => at + turn).Strict()
               from room in Fault.Unless(edges[^1] <= circle.Angle * (1d + RhinoMath.SqrtEpsilon), RhinoReason.OutOfRange, (edges[^1], circle.Angle))
               from opened in Opened(steps, edges.Map(at => circle.PointAt(circle.AngleDomain.T0 + double.Min(circle.Angle, at))).Strict())
               select opened;

        Fin<double> Turn(double across) {
            double ratio = across / (2d * circle.Radius);
            return Fault.Unless(ratio is >= 0d and <= 1d + RhinoMath.ZeroTolerance, RhinoReason.OutOfRange, across).Map(_ => 2d * double.Asin(double.Min(1d, ratio)));
        }
    }

    // --- [CURVES]

    private Fin<double> Fitted(Curve curve, double widest) {
        double tolerance = widest * RhinoMath.SqrtEpsilon;
        return Overshoot(widest).Bind(last => last >= -tolerance ? widest
            : Try.lift<double>(() => Brent.TryFindRoot(width => Overshoot(width).ThrowIfFail(), tolerance, widest, tolerance, Tries, out double root)
                ? root : Fault.Of(RhinoReason.OutOfRange, widest)).Run());

        Fin<double> Overshoot(double width) {
            Seq<(double Length, bool Open)> steps = Steps(width);
            return Walked(curve, steps.Init, RhinoMath.SqrtEpsilon).Map(stations =>
                stations.At(steps.Count - 1).Map(start => curve.PointAtEnd.DistanceTo(curve.PointAt(start)) - steps[^1].Length).IfNone(-width));
        }
    }

    private static Fin<Seq<double>> Walked(Curve curve, Seq<(double Length, bool Open)> steps, double share)
        => Tolerances.Validated(steps.Min(static step => step.Length) * share, RhinoMath.SqrtEpsilon, RhinoMath.DefaultAngleTolerance)
            .Bind(tolerances => new Spacing.Chords(steps.Map(static step => step.Length).Strict()) { Maximum = steps.Count }.On(tolerances, curve));
}
