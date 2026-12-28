using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ParameterSpan {
    public double Start { get; }
    public double End { get; }
    public double Length => End - Start;

    public double At(double normalized) => double.Lerp(Start, End, normalized);

    public double Normalized(double value) => (value - Start) / Length;

    public bool Contains(double value) => value >= Start && value <= End;

    public double Clamp(double value) => double.Clamp(value, Start, End);

    public Option<ParameterSpan> Overlap(ParameterSpan other) => Validated(double.Max(Start, other.Start), double.Min(End, other.End)).ToOption();

    public Fin<ParameterSpan> Union(ParameterSpan other) => Validated(double.Min(Start, other.Start), double.Max(End, other.End));

    public Fin<(ParameterSpan First, ParameterSpan Second)> Split(double parameter)
        => (Validated(Start, parameter), Validated(parameter, End)).Apply(static (first, second) => (First: first, Second: second)).As();

    public Fin<ParameterSpan> SubSpan(double fromNormalized, double toNormalized) => Validated(At(fromNormalized), At(toNormalized));

    public Fin<Seq<ParameterSpan>> Subdivide(int panels)
        => guard<Error>(panels >= 1 && panels < System.Array.MaxLength, () => new GeometryReason.Cardinality<int>(panels)).ToFin()
            .Bind(_ => {
                Seq<double> knots = toSeq(Generate.LinearSpaced(panels + 1, Start, End)).Strict();
                return knots.Zip(knots.Tail).Traverse(static pair => Validated(pair.First, pair.Second)).As();
            });

    [MethodShape]
    public static Fin<ParameterSpan> Validated(double start, double end)
        => (guard<Error>(double.IsFinite(start) && double.IsFinite(end) && double.IsFinite(end - start), () => new GeometryReason.Range<(double, double)>((start, end))).ToFin(),
            guard<Error>(start < end, () => new GeometryReason.Order<double>(start, end)).ToFin())
            .Apply((_, _) => new ParameterSpan(start, end)).As();
}
