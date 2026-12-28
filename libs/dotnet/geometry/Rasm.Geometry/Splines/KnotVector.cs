using System.Numerics;

namespace Rasm.Geometry.Splines;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class KnotVector {
    public int Degree { get; }
    public Seq<double> Knots { get; }

    public int Count => Knots.Count - Degree - 1;

    public bool IsBezier => Count == Degree + 1 && Knots[0] == Knots[Degree] && Knots[Count] == Knots[^1];

    public ParameterSpan Domain => ParameterSpan.Of(Knots[Degree], Knots[Count]);

    public Seq<double> Breaks => toSeq(Knots.Skip(Degree + 1).Take(Count - Degree - 1).AsEnumerable().Distinct()).Strict();

    [MethodShape]
    public static Fin<KnotVector> Validated(int degree, Seq<double> knots)
        => from sized in (Fault.Unless(degree >= 1, GeometryReason.OutOfRange, degree),
                   Fault.Unless(knots.Count >= 2L * (degree + 1L), GeometryReason.Count, knots.Count),
                   Fault.Unless(knots.ForAll(double.IsFinite), GeometryReason.OutOfRange, knots))
               .Apply(static (_, _, _) => unit).As()
           let held = knots.Strict()
           let interior = held.Skip(degree + 1).Take(held.Count - 2 * (degree + 1)).Strict()
           from rising in (Fault.Unless(held.Zip(held.Tail).ForAll(static pair => pair.First <= pair.Second), GeometryReason.Order, knots),
                   Fault.Unless(held[degree] < held[degree + 1] && held[^(degree + 2)] < held[^(degree + 1)]
                       && interior.Zip(interior.Skip(degree)).ForAll(static pair => pair.First < pair.Second), GeometryReason.Degenerate, knots))
               .Apply(static (_, _) => unit).As()
           select new KnotVector(degree, held);

    public static Fin<KnotVector> Clamped(int degree, Seq<double> breaks, int multiplicity = 1)
        => (Fault.Unless(degree >= 1, GeometryReason.OutOfRange, degree),
            Fault.Unless(breaks.Count >= 2, GeometryReason.Count, breaks.Count),
            Fault.Unless(multiplicity >= 1 && multiplicity <= degree, GeometryReason.OutOfRange, multiplicity))
            .Apply(static (_, _, _) => unit).As()
            .Bind(_ => Validated(degree, breaks.Map((at, index) =>
                toSeq(Enumerable.Repeat(at, index is 0 || index == breaks.Count - 1 ? degree + 1 : multiplicity))).Flatten().Strict()));

    public int Multiplicity(double knot) => Knots.Count(held => held == knot);

    internal int SpanAt(double at) {
        ReadOnlySpan<double> knots = Knots.AsSpan();
        (int low, int high) = (Degree, Count);
        while (high - low > 1) {
            int middle = low + (high - low) / 2;
            (low, high) = knots[middle] <= at ? (middle, high) : (low, middle);
        }

        return low;
    }

    internal int Basis<T>(T at, Span<T> weights, Span<T> slopes) where T : unmanaged, IFloatingPointIeee754<T> {
        ReadOnlySpan<double> knots = Knots.AsSpan();
        int span = SpanAt(double.CreateChecked(at));
        T degree = T.CreateChecked(Degree);
        weights[0] = T.One;
        for (int order = 1; order <= Degree; order++) {
            bool sloped = order == Degree && !slopes.IsEmpty;
            (T carried, T prior) = (T.Zero, T.Zero);
            for (int row = 0; row < order; row++) {
                double lower = knots[span + row + 1 - order];
                double upper = knots[span + row + 1];
                T width = T.CreateChecked(upper - lower);
                T weight = weights[row];
                if (sloped) {
                    T share = weight / width;
                    slopes[row] = degree * (prior - share);
                    prior = share;
                }

                weights[row] = carried + (T.CreateChecked(upper) - at) / width * weight;
                carried = (at - T.CreateChecked(lower)) / width * weight;
            }

            weights[order] = carried;
            if (sloped)
                slopes[order] = degree * prior;
        }

        return span - Degree;
    }

    internal KnotVector Inserted(double knot) {
        int span = SpanAt(knot);
        return new(Degree, (Knots.Take(span + 1).Add(knot) + Knots.Skip(span + 1)).Strict());
    }
}
