namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IDistribution {
    public double Least { get; }

    public double Most { get; }

    public double ShareBelow(double value);

    public double ValueAt(double share);
}

public sealed class EmpiricalDistribution : IDistribution {
    private readonly Seq<(double Value, double Place)> _rows;

    public double Least => _rows[0].Value;

    public double Most => _rows[^1].Value;

    private EmpiricalDistribution(Seq<(double Value, double Place)> rows) => _rows = rows;

    public static Fin<EmpiricalDistribution> Of(Seq<double> values) => Of(values.Map(static value => (value, 1d)));

    public static Fin<EmpiricalDistribution> Of(Seq<(double Value, double Weight)> samples) {
        Seq<(double Value, double Weight)> held = toSeq(samples.Filter(static sample => double.IsFinite(sample.Value) && sample.Weight is > 0d and < double.PositiveInfinity)
            .OrderBy(static sample => sample.Value)).Strict();
        Seq<double> sums = held.Scan(0d, static (sum, sample) => sum + sample.Weight).Tail.Strict();
        return Fault.Unless(!held.IsEmpty, EditingReason.Missing, nameof(samples))
            .Map(_ => new EmpiricalDistribution(held.Zip(sums, (sample, sum) => (sample.Value, sum / sums[^1])).Strict()));
    }

    // --- [SHARES]

    public double ShareBelow(double value)
        => _rows.Reached(value, static row => row.Value) switch {
            0 => 0d,
            var reached when reached == _rows.Count => 1d,
            var reached => Between(reached, value, static row => row.Value, static row => row.Place),
        };

    public double ValueAt(double share)
        => _rows.Reached(double.Clamp(share, 0d, 1d), static row => row.Place) switch {
            0 => Least,
            var reached when reached == _rows.Count => Most,
            var reached => Between(reached, double.Clamp(share, 0d, 1d), static row => row.Place, static row => row.Value),
        };

    private double Between(int reached, double at, Func<(double Value, double Place), double> known, Func<(double Value, double Place), double> sought) {
        ((double Value, double Place) low, (double Value, double Place) high) = (_rows[reached - 1], _rows[reached]);
        return double.Lerp(sought(low), sought(high), (at - known(low)) / (known(high) - known(low)));
    }
}
