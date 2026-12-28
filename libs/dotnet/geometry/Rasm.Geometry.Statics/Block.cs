using System.Numerics;
using Rasm.Geometry.Curves;

namespace Rasm.Geometry.Statics;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Block(Joint Start, Joint End, Seq<Complex> Outline) {
    public static Fin<Seq<Block>> Cut(ParametricCurve edge, Seq<double> shares, double depth, double chordTolerance, double gap = 0d, Option<Complex> aim = default)
        => from valid in (Fault.Unless(shares.Count >= 2, GeometryReason.Count, shares.Count),
                   Fault.Unless(shares.ForAll(static share => share is >= 0d and <= 1d) && shares.Zip(shares.Tail).ForAll(static pair => pair.First < pair.Second), GeometryReason.Order, shares),
                   Fault.Unless(depth is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, depth),
                   Fault.Unless(gap is >= 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, gap))
               .Apply(static (_, _, _, _) => unit).As()
           from samples in edge.Sample(chordTolerance)
           from flat in Fault.Unless(samples.ForAll(at => double.Abs(at.Position.Z) <= chordTolerance), GeometryReason.Shape, edge.Domain)
           let length = edge.Length()
           let last = shares.Count - 2
           let spans = shares.Zip(shares.Tail).Map((pair, block) => (
               Start: pair.First * length + (block is 0 ? 0d : gap / 2d), End: pair.Second * length - (block == last ? 0d : gap / 2d))).Strict()
           from open in spans.Map(static (span, block) => Fault.Unless(span.Start < span.End, GeometryReason.OutOfRange, span, block)).Traverse(identity).As()
           from starts in edge.AtLengths(spans.Map(static span => span.Start).Strict())
           from ends in edge.AtLengths(spans.Map(static span => span.End).Strict())
           select starts.Zip(ends).Map(cut => Between(edge, samples, cut.First, cut.Second, depth, aim)).Strict();

    private static Block Between(ParametricCurve edge, Seq<CurvePoint> samples, CurvePoint first, CurvePoint last, double depth, Option<Complex> aim) {
        Seq<Joint> rungs = (first.Cons(samples.Filter(at => at.Parameter > first.Parameter && at.Parameter < last.Parameter)).Add(last))
            .Map(at => Across(edge, at, depth, aim)).Strict();
        return new(rungs[0], rungs[^1], (rungs.Map(static rung => rung.Intrados) + rungs.Rev().Map(static rung => rung.Extrados)).Strict());
    }

    private static Joint Across(ParametricCurve edge, CurvePoint at, double depth, Option<Complex> aim) {
        double beside = 1e-9d * edge.Domain.Length;
        (Complex Outward, double Bend) before = Side(double.Max(at.Parameter - beside, edge.Domain.Start));
        (Complex Outward, double Bend) after = Side(double.Min(at.Parameter + beside, edge.Domain.End));
        Complex point = at.Position.Planar;
        Complex along = aim.Map(center => point - center).IfNone(before.Outward + after.Outward);
        Complex direction = along / Complex.Abs(along);
        return new(point, point + direction * ((Reach(before) + Reach(after)) / 2d));

        (Complex Outward, double Bend) Side(double parameter) {
            CurvePoint side = edge.Evaluate(parameter);
            return (Complex.ImaginaryOne * side.Tangent.Map(static tangent => tangent.Planar).IfNone(Complex.NaN), -side.SignedCurvature(new(0d, 0d, 1d)));
        }

        double Reach((Complex Outward, double Bend) side) {
            double facing = direction.Dot(side.Outward);
            double spread = depth * side.Bend;
            return depth * (2d + spread) / (facing + double.Sqrt(facing * facing + spread * (2d + spread)));
        }
    }
}
