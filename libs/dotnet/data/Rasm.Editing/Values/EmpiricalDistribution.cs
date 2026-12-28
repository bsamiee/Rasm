using System.Collections.Generic;
using System.ComponentModel;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("How values spread, each counted by its weight, as the lengths of bricks by their number or the rain on a wall by the area it reaches")]
public sealed class EmpiricalDistribution {
    private readonly struct Bound(double sought) : IComparable<double> {
        public int CompareTo(double other) => other <= sought ? 1 : -1;
    }

    private readonly double[] _values;
    private readonly double[] _shares;

    public double Least => _values[0];

    public double Most => _values[^1];

    [Description("Weight of all its values together")]
    public double Weight { get; }

    private EmpiricalDistribution(double[] values, double[] weights) {
        System.Array.Sort(values, weights);
        for (int index = 1; index < weights.Length; index++)
            weights[index] += weights[index - 1];
        Weight = weights[^1];
        (_values, _shares) = (values, [.. weights.Select(sum => sum / weights[^1])]);
    }

    public static Fin<EmpiricalDistribution> Of(Seq<double> values) => Of(values.Map(static value => (value, 1d)));

    [Description("A value that is no finite number counts for nothing, as does one without weight")]
    public static Fin<EmpiricalDistribution> Of(IEnumerable<(double Value, double Weight)> samples) {
        (double Value, double Weight)[] held = [.. samples.Where(static sample => double.IsFinite(sample.Value) && sample.Weight is > 0d and < double.PositiveInfinity)];
        return Fault.Unless(held.Length > 0, EditingReason.Missing, nameof(samples))
            .Map(_ => new EmpiricalDistribution([.. held.Select(static sample => sample.Value)], [.. held.Select(static sample => sample.Weight)]));
    }

    // --- [SHARES]

    public double ShareBelow(double value) => Between(value, _values, _shares, before: 0d);

    public double ValueAt(double share) => Between(double.Clamp(share, 0d, 1d), _shares, _values, before: Least);

    private static double Between(double at, double[] known, double[] sought, double before)
        => ~known.AsSpan().BinarySearch(new Bound(at)) switch {
            0 => before,
            var reached when reached == known.Length => sought[^1],
            var reached => double.Lerp(sought[reached - 1], sought[reached], (at - known[reached - 1]) / (known[reached] - known[reached - 1])),
        };
}
