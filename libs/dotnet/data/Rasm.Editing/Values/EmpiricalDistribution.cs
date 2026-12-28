using System.Collections.Generic;
using System.Numerics.Tensors;
using Rasm.Traversals;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class EmpiricalDistribution {
    private readonly double[] _values;
    private readonly double[] _shares;

    public double Least => _values[0];

    public double Most => _values[^1];

    public double Weight { get; }

    private EmpiricalDistribution(double[] values, double[] weights) {
        System.Array.Sort(values, weights);
        for (int index = 1; index < weights.Length; index++)
            weights[index] += weights[index - 1];
        Weight = weights[^1];
        TensorPrimitives.Divide(weights, Weight, weights);
        (_values, _shares) = (values, weights);
    }

    public static Fin<EmpiricalDistribution> Of(Seq<double> values) => Of(values.Map(static value => (value, 1d)));

    public static Fin<EmpiricalDistribution> Of(IEnumerable<(double Value, double Weight)> samples) {
        (double Value, double Weight)[] held = [.. samples.Where(static sample => double.IsFinite(sample.Value) && sample.Weight is > 0d and < double.PositiveInfinity)];
        return Fault.Unless(held.Length > 0, EditingReason.Missing, nameof(samples))
            .Map(_ => new EmpiricalDistribution([.. held.Select(static sample => sample.Value)], [.. held.Select(static sample => sample.Weight)]));
    }

    // --- [SHARES]

    public double ShareBelow(double value) => Between(value, _values, _shares, before: 0d);

    public double ValueAt(double share) => Between(double.Clamp(share, 0d, 1d), _shares, _values, before: Least);

    private static double Between(double at, ReadOnlySpan<double> known, ReadOnlySpan<double> sought, double before)
        => known.UpperBound(at) switch {
            0 => before,
            var reached when reached == known.Length => sought[^1],
            var reached => double.Lerp(sought[reached - 1], sought[reached], (at - known[reached - 1]) / (known[reached] - known[reached - 1])),
        };
}
