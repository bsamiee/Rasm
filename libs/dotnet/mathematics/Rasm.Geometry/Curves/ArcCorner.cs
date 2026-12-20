using System.Numerics;

namespace Rasm.Geometry.Curves;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class ArcCorner {
    public static readonly ArcCorner Round = new(nameof(Round), static (_, _, _) => true);
    public static readonly ArcCorner Extended = new(nameof(Extended), static (_, _, _) => false);
    public static readonly ArcCorner ByCurvature = new(nameof(ByCurvature), static (before, after, distance) => before.Sweep * distance >= 0d || after.Sweep * distance >= 0d);

    [UseDelegateFromConstructor]
    internal partial bool Fillet(CircularArc before, CircularArc after, double distance);

    internal Fin<Seq<CircularArc>> Join(CircularArc before, CircularArc after, double distance, double tolerance) {
        Complex end = before.End;
        Complex incoming = before.Heading(end);
        Complex turn = Complex.Conjugate(incoming) * after.Heading(after.Start);
        double beforeRadius = before.Radius;
        double afterRadius = after.Radius;
        double cuspCurvature = double.Sign(before.Sweep) / beforeRadius + double.Sign(after.Sweep) / afterRadius;
        bool open = turn.Real < 0d && double.Abs(turn.Imaginary * distance) <= tolerance
            ? cuspCurvature * distance >= 0d
            : turn.Imaginary * distance < 0d;
        Complex filletCenter = end - Complex.ImaginaryOne * incoming * distance;
        double beforeSpan = tolerance / beforeRadius;
        double afterSpan = tolerance / afterRadius;
        return (Complex.Abs(end - after.Start) <= tolerance, open && Fillet(before, after, distance)) switch {
            (true, _) => Seq(before, after),
            (false, true) => Seq(before, new CircularArc(filletCenter, end, double.CopySign(double.Abs(((after.Start - filletCenter) / (end - filletCenter)).Phase), -distance)), after),
            (false, false) => toSeq(before.Circle.Crossings(after.Circle, tolerance)
                .Map(at => {
                    double first = ((at - before.Center) / (end - before.Center)).Phase;
                    double second = ((at - after.Center) / (after.Start - after.Center)).Phase;
                    bool consistent = open
                        ? first * double.Sign(before.Sweep) >= -beforeSpan && second * double.Sign(after.Sweep) <= afterSpan
                        : first * double.Sign(before.Sweep) <= beforeSpan && second * double.Sign(after.Sweep) >= -afterSpan;
                    return (Point: at, First: first, Second: second, Consistent: consistent, Travel: double.Abs(first) * beforeRadius + double.Abs(second) * afterRadius);
                })
                .Filter(candidate => (before.Sweep + candidate.First) * before.Sweep > 0d && (after.Sweep - candidate.Second) * after.Sweep > 0d)
                .OrderByDescending(static row => row.Consistent)
                .ThenBy(static row => row.Travel)).Head
                .ToFin(new GeometryReason.Degenerate<(CircularArc, CircularArc)>((before, after)))
                .Map(chosen => Seq(
                    before with { Sweep = before.Sweep + chosen.First },
                    new CircularArc(after.Center, chosen.Point, after.Sweep - chosen.Second))),
        };
    }
}
