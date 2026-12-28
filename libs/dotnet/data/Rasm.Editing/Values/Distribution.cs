namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IDistribution {
    public double Least { get; }

    public double Most { get; }

    public double ShareBelow(double value);

    public double ValueAt(double share);

    public Seq<double> Histogram(int bins);
}

public sealed class Distribution : IDistribution {
    private readonly Seq<(double Value, double Place, double Share)> _rows;

    public double Least => _rows[0].Value;

    public double Most => _rows[^1].Value;

    private Distribution(Seq<(double Value, double Place, double Share)> rows) => _rows = rows;

    public static Fin<Distribution> Of(Seq<double> values) => Of(values.Map(static value => (value, 1d)));

    public static Fin<Distribution> Of(Seq<(double Value, double Weight)> samples) {
        Seq<(double Value, double Weight)> held = toSeq(samples.Filter(static sample => double.IsFinite(sample.Value) && sample.Weight is > 0d and < double.PositiveInfinity)
            .OrderBy(static sample => sample.Value)).Strict();
        Seq<double> before = held.Scan(0d, static (sum, sample) => sum + sample.Weight).Strict();
        return Fault.Unless(!held.IsEmpty, EditingReason.Missing, nameof(samples)).Map(_ => new Distribution(held.Zip(before,
            (sample, sum) => (sample.Value, held.Count > 1 ? sum / before[^2] : 0d, sample.Weight / before[^1])).Strict()));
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
            var reached when reached == _rows.Count => Most,
            var reached => Between(reached, double.Clamp(share, 0d, 1d), static row => row.Place, static row => row.Value),
        };

    private double Between(int reached, double at, Func<(double Value, double Place, double Share), double> known, Func<(double Value, double Place, double Share), double> sought) {
        ((double Value, double Place, double Share) low, (double Value, double Place, double Share) high) = (_rows[reached - 1], _rows[reached]);
        return double.Lerp(sought(low), sought(high), (at - known(low)) / (known(high) - known(low)));
    }

    public Seq<double> Histogram(int bins) {
        int count = int.Max(1, bins);
        HashMap<int, double> sums = toHashMap(_rows.AsEnumerable().AggregateBy(
                row => Most > Least ? int.Min((int)((row.Value - Least) / (Most - Least) * count), count - 1) : 0, 0d, static (sum, row) => sum + row.Share)
            .Select(static entry => (entry.Key, entry.Value)));
        return toSeq(Enumerable.Range(0, count)).Map(bin => sums.Find(bin).IfNone(0d)).Strict();
    }
}
