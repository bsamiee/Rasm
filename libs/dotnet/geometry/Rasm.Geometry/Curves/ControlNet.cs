using System.Numerics;
using System.Runtime.Intrinsics;
using CommunityToolkit.HighPerformance.Buffers;

namespace Rasm.Geometry.Curves;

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

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class ControlNet {
    private const int Pocket = 64;

    public Seq<KnotVector> Axes { get; }

    public Seq<Vector256<double>> Controls { get; }

    public bool IsRational => Controls.Exists(static control => control[3] is not 1d);

    public Vector3D<double> this[int u, int v = 0, int w = 0] => Cartesian(Controls[u + Count(0) * (v + Count(1) * w)]);

    public Option<Bounds> Bounds
        => Controls.ForAll(static control => control[3] > 0d) && Controls.Map(Cartesian).Strict() is var points && points.ForAll(static point => point.IsFinite)
            ? Some(Geometry.Bounds.FiniteExtent(points))
            : None;

    // --- [CREATION]

    [MethodShape]
    public static Fin<ControlNet> Validated(Seq<KnotVector> axes, Seq<Vector256<double>> controls)
        => Sized(axes.Map(static axis => (long)axis.Count), controls)
            .Map(_ => new ControlNet(axes.Strict(), controls.Strict()));

    public static Fin<ControlNet> Of(Seq<KnotVector> axes, Seq<Vector3D<double>> points, Seq<double> weights = default)
        => Weighted(points, weights).Bind(controls => Validated(axes, controls));

    public static Fin<ControlNet> Bezier(Seq<int> degrees, Seq<Vector3D<double>> points, Seq<double> weights = default)
        => from controls in Weighted(points, weights)
           from sized in Sized(degrees.Map(static degree => degree + 1L), controls)
           from axes in degrees.Traverse(static degree => KnotVector.Clamped(degree, [0d, 1d])).As()
           select new ControlNet(axes.Strict(), controls);

    private static Fin<Seq<Vector256<double>>> Weighted(Seq<Vector3D<double>> points, Seq<double> weights)
        => Fault.Unless(weights.IsEmpty || weights.Count == points.Count, GeometryReason.Count, (points.Count, weights.Count))
            .Map(_ => points.Map((point, index) => Homogeneous(point, weights.IsEmpty ? 1d : weights[index])).Strict());

    public static Fin<ControlNet> Power(Seq<(int Degree, ParameterSpan Span)> axes, Seq<Vector256<double>> coefficients)
        => from sized in Sized(axes.Map(static axis => axis.Degree + 1L), coefficients)
           from knots in axes.Traverse(static axis => KnotVector.Clamped(axis.Degree, [axis.Span.Start, axis.Span.End])).As()
           select new ControlNet(knots.Strict(), toSeq(Bernstein(axes, coefficients)));

    private static Fin<Unit> Sized(Seq<long> counts, Seq<Vector256<double>> controls)
        => (Fault.Unless(counts.Count is >= 1 and <= 3, GeometryReason.Count, counts.Count),
            Fault.Unless(counts.Fold((Int128)1, static (product, count) => product * count) == controls.Count, GeometryReason.Count, controls.Count),
            Fault.Unless(controls.ForAll(static control => Vector256.EqualsAll(control - control, Vector256<double>.Zero)), GeometryReason.OutOfRange, controls))
            .Apply(static (_, _, _) => unit).As();

    private static Vector256<double>[] Bernstein(Seq<(int Degree, ParameterSpan Span)> axes, Seq<Vector256<double>> coefficients) {
        Vector256<double>[] cells = [.. coefficients];
        int width = 1;
        foreach ((int degree, ParameterSpan span) in axes) {
            int lane = width * (degree + 1);
            Vector256<double>[] constant = new Vector256<double>[width];
            for (int start = 0; start < cells.Length; start += lane)
                Rebased(cells.AsSpan(start, lane), constant, degree, span);
            width = lane;
        }

        return cells;
    }

    private static void Rebased(Span<Vector256<double>> cells, Span<Vector256<double>> constant, int degree, ParameterSpan span) {
        int width = constant.Length;
        for (int order = 1; order <= degree; order++) {
            Span<Vector256<double>> raised = cells[((degree - order) * width)..];
            raised[..width].CopyTo(constant);
            for (int place = 0; place <= order; place++) {
                double prior = span.End * place / order;
                double next = span.Start * (order - place) / order;
                for (int cell = 0; cell < width; cell++) {
                    int at = place * width + cell;
                    raised[at] = constant[cell]
                        + (place > 0 ? raised[at] * prior : Vector256<double>.Zero)
                        + (place < order ? raised[at + width] * next : Vector256<double>.Zero);
                }
            }
        }
    }

    // --- [EVALUATION]

    public Vector3D<double> At(Vector3D<double> parameters) {
        using SpanOwner<double> rented = Workspace > Pocket ? SpanOwner<double>.Allocate(Workspace) : SpanOwner<double>.Empty;
        return Placed(parameters, Workspace > Pocket ? rented.Span : stackalloc double[Pocket]);
    }

    public (Vector3D<double> Point, Vector3D<double> Du, Vector3D<double> Dv, Vector3D<double> Dw) Evaluate(Vector3D<double> parameters) {
        using SpanOwner<double> basis = SpanOwner<double>.Allocate(Workspace);
        int first = Weighed(parameters, basis.Span, sloped: true);
        Vector256<double> value = Blended(first, basis.Span, sloped: -1);
        Vector3D<double> point = Cartesian(value);
        return (point, Partial(basis.Span, 0), Partial(basis.Span, 1), Partial(basis.Span, 2));

        Vector3D<double> Partial(ReadOnlySpan<double> weights, int axis) {
            Vector256<double> slope = Blended(first, weights, axis);
            return (Numerator(slope) - slope[3] * point) / value[3];
        }
    }

    public Fin<Unit> Sample(ReadOnlyMemory<Vector3D<double>> parameters, Memory<Vector3D<double>> points, int bands = 1)
        => Vectors.Fill(parameters, points, bands, (at, into) => {
            using SpanOwner<double> basis = SpanOwner<double>.Allocate(Workspace);
            for (int index = 0; index < at.Length; index++)
                into[index] = Placed(at[index], basis.Span);
        });

    private int Workspace => 2 * (Order(0) + Order(1) + Order(2));

    private Vector3D<double> Placed(Vector3D<double> parameters, Span<double> basis)
        => Cartesian(Blended(Weighed(parameters, basis, sloped: false), basis, sloped: -1));

    private int Count(int axis) => axis < Axes.Count ? Axes[axis].Count : 1;

    private int Order(int axis) => axis < Axes.Count ? Axes[axis].Degree + 1 : 1;

    private int Weighed(Vector3D<double> parameters, Span<double> basis, bool sloped) {
        (int first, int stride) = (0, 1);
        for (int axis = 0; axis < 3; axis++) {
            int order = Order(axis);
            Span<double> weights = basis[..order];
            Span<double> slopes = basis.Slice(order, order);
            if (axis < Axes.Count) {
                first += stride * Axes[axis].Basis(axis switch { 0 => parameters.X, 1 => parameters.Y, _ => parameters.Z }, weights, sloped ? slopes : default);
                stride *= Axes[axis].Count;
            } else {
                (weights[0], slopes[0]) = (1d, 0d);
            }

            basis = basis[(2 * order)..];
        }

        return first;
    }

    private Vector256<double> Blended(int first, ReadOnlySpan<double> basis, int sloped) {
        (int du, int dv, int dw) = (Order(0), Order(1), Order(2));
        (int line, int sheet) = (Count(0), Count(0) * Count(1));
        ReadOnlySpan<double> u = basis.Slice(sloped is 0 ? du : 0, du);
        ReadOnlySpan<double> v = basis.Slice(2 * du + (sloped is 1 ? dv : 0), dv);
        ReadOnlySpan<double> w = basis.Slice(2 * (du + dv) + (sloped is 2 ? dw : 0), dw);
        ReadOnlySpan<Vector256<double>> controls = Controls.AsSpan()[first..];
        Vector256<double> volume = Vector256<double>.Zero;
        for (int layer = 0; layer < dw; layer++) {
            Vector256<double> patch = Vector256<double>.Zero;
            for (int row = 0; row < dv; row++) {
                ReadOnlySpan<Vector256<double>> lane = controls.Slice(layer * sheet + row * line, du);
                Vector256<double> curve = Vector256<double>.Zero;
                for (int column = 0; column < lane.Length; column++)
                    curve += lane[column] * u[column];
                patch += curve * v[row];
            }

            volume += patch * w[layer];
        }

        return volume;
    }

    // --- [EDITS]

    public ControlNet Transformed(AffineMap map)
        => new(Axes, Controls.Map(control => {
            Vector3D<double> moved = map.ApplyVector(Numerator(control)) + control[3] * map.Translation;
            return Vector256.Create(moved.X, moved.Y, moved.Z, control[3]);
        }).Strict());

    public Fin<ControlNet> Refined(int axis, double knot, int times = 1)
        => from held in Fault.Unless(axis >= 0 && axis < Axes.Count, GeometryReason.OutOfRange, axis)
           let along = Axes[axis]
           from inside in (Fault.Unless(knot > along.Domain.Start && knot < along.Domain.End, GeometryReason.OutOfRange, knot),
                   Fault.Unless(times >= 0 && along.Multiplicity(knot) + (long)times <= along.Degree, GeometryReason.OutOfRange, times))
               .Apply(static (_, _) => unit).As()
           select Enumerable.Range(0, times).Aggregate(this, (net, _) => net.Inserted(axis, knot));

    private ControlNet Inserted(int axis, double knot) {
        KnotVector along = Axes[axis];
        int span = along.SpanAt(knot);
        int width = axis switch { 0 => 1, 1 => Count(0), _ => Count(0) * Count(1) };
        int lane = width * along.Count;
        Vector256<double>[] controls = new Vector256<double>[Controls.Count / along.Count * (along.Count + 1)];
        for (int index = 0; index < controls.Length; index++) {
            (int block, int within) = int.DivRem(index, lane + width);
            int place = within / width;
            int source = block * lane + within;
            double share = place <= span - along.Degree ? 1d
                : place > span ? 0d
                : (knot - along.Knots[place]) / (along.Knots[place + along.Degree] - along.Knots[place]);
            controls[index] = share switch {
                1d => Controls[source],
                0d => Controls[source - width],
                _ => Controls[source] * share + Controls[source - width] * (1d - share),
            };
        }

        return new(Axes.Map((held, index) => index == axis ? along.Inserted(knot) : held).Strict(), toSeq(controls));
    }

    // --- [CONTROLS]

    internal static Vector256<double> Homogeneous(Vector3D<double> point, double weight = 1d)
        => Vector256.Create(point.X * weight, point.Y * weight, point.Z * weight, weight);

    private static Vector3D<double> Numerator(Vector256<double> control) => new(control[0], control[1], control[2]);

    private static Vector3D<double> Cartesian(Vector256<double> control) => control[3] is 1d ? Numerator(control) : Numerator(control) / control[3];
}
