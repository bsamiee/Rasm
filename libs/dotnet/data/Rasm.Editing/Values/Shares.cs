using System.ComponentModel;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Share(double Weight, double Part) {
    public bool Held { get; init; }

    [Description("Weight it had before it was pushed to nothing, so that it can return in its old proportion")]
    internal double Remembered { get; init; }

    internal double Proportion => Weight > 0d ? Weight : Remembered;
}

public sealed record Shares : IInterpolated<Shares> {
    private readonly double _total;

    public Seq<Share> Rows { get; }

    public Seq<double> Weights => Rows.Map(static row => row.Weight);

    public Seq<double> Edges => Rows.Scan(0d, static (sum, row) => double.Min(1d, sum + row.Part)).Strict();

    private Shares(Seq<Share> rows, double total) => (Rows, _total) = (rows.Strict(), total);

    [MethodShape]
    public static Fin<Shares> Of(Seq<double> weights)
        => from present in Fault.Unless(!weights.IsEmpty, EditingReason.Missing, nameof(weights))
           from valid in weights.Traverse(static weight => Fault.Unless(weight is >= 0d and < double.PositiveInfinity, EditingReason.Range, weight)).As()
           let total = weights.Sum(identity)
           from finite in Fault.Unless(double.IsFinite(total), EditingReason.Range, weights)
           select total > 0d
               ? new Shares(weights.Map(weight => new Share(weight, weight / total)), total)
               : new Shares(weights.Map(_ => new Share(1d, 1d / weights.Count)), weights.Count);

    // --- [EDITS]

    public Fin<Shares> With(int index, double share)
        => from row in Row(index)
           from valid in Fault.Unless(share is >= 0d and <= 1d, EditingReason.Range, share)
           select Stated(Rows, index, share, static other => other.Held);

    public Fin<Shares> Added(double share)
        => Fault.Unless(share is >= 0d and <= 1d, EditingReason.Range, share)
            .Map(_ => Stated(Rows.Add(new Share(0d, 0d)), Rows.Count, share, Kept(Rows)));

    public Fin<Shares> Without(int index)
        => from row in Row(index)
           from left in Fault.Unless(Rows.Count > 1, EditingReason.Missing, index)
           let rest = Rows.Omitted(index)
           let kept = Kept(rest)
           select Filled(rest, at => kept(rest[at]));

    public Fin<Shares> Moved(int index, int to)
        => from row in Row(index)
           from place in Row(to)
           select new Shares(Rows.Relocated(index, to), _total);

    [Description("Moves the boundary between two neighbors by a share of the whole. Each keeps a stated least share, or what the smaller one has where that is less")]
    public Fin<Shares> Traded(int boundary, double amount, double least = 0d)
        => from before in Free(boundary)
           from after in Free(boundary + 1)
           from finite in Fault.Unless(double.IsFinite(amount), EditingReason.Range, amount)
           let kept = double.Min(least * _total, double.Min(before.Weight, after.Weight))
           let moved = double.Clamp(amount * _total, kept - before.Weight, after.Weight - kept)
           select new Shares(Rows.Map((row, at) => (at - boundary) switch {
               0 => Weighed(row, row.Weight + moved),
               1 => Weighed(row, row.Weight - moved),
               _ => row,
           }), _total);

    public Fin<Shares> Holding(int index, bool held)
        => Row(index).Map(_ => new Shares(Rows.Map((row, at) => at == index ? row with { Held = held } : row), _total));

    private static Func<Share, bool> Kept(Seq<Share> others) => row => row.Held && others.Exists(static other => !other.Held);

    private Shares Stated(Seq<Share> rows, int index, double share, Func<Share, bool> keeps) {
        double free = Left(rows.Map((row, at) => at != index && keeps(row) ? row.Weight : 0d));
        bool yields = rows.Map((row, at) => at != index && !keeps(row)).Exists(identity);
        double weight = yields ? double.Min(share * _total, free) : free;
        return Filled(rows.Map((row, at) => at == index ? Weighed(row, weight) : row).Strict(), at => at == index || keeps(rows[at]));
    }

    private Shares Filled(Seq<Share> rows, Func<int, bool> stated) {
        Seq<Share> giving = rows.Map((row, at) => (Row: row, Gives: !stated(at))).Filter(static entry => entry.Gives).Map(static entry => entry.Row).Strict();
        double left = Left(rows.Map((row, at) => stated(at) ? row.Weight : 0d));
        (double weights, double proportions) = (giving.Sum(static row => row.Weight), giving.Sum(static row => row.Proportion));
        return new(rows.Map((row, at) => stated(at) ? row : Given(row)), _total);

        Share Given(Share row) {
            double weight = left * (weights > 0d ? row.Weight / weights : proportions > 0d ? row.Proportion / proportions : 1d / giving.Count);
            return Weighed(row, weight) with { Remembered = weight > 0d ? 0d : row.Proportion };
        }
    }

    private Share Weighed(Share row, double weight) => row with { Weight = weight, Part = weight / _total, Remembered = 0d };

    private double Left(Seq<double> taken) => _total - taken.Sum(identity) is var left && left > _total * 1e-12d ? left : 0d;

    private Fin<Share> Row(int index)
        => Fault.Unless(index >= 0 && index < Rows.Count, EditingReason.Missing, index).Map(_ => Rows[index]);

    private Fin<Share> Free(int index)
        => from row in Row(index)
           from free in Fault.Unless(!row.Held, EditingReason.ReadOnly, index)
           select row;

    // --- [INTERPOLATION]

    public Option<Shares> Toward(Shares to, float progress)
        => float.IsFinite(progress) && Rows.Count == to.Rows.Count
            ? Some(Filled(Rows.Zip(to.Rows, (row, other) => Weighed(row, _total * double.Max(0d, double.Lerp(row.Part, other.Part, progress)))).Strict(), static _ => false))
            : None;

    public float Distance(Shares to)
        => Rows.Count == to.Rows.Count ? (float)(Rows.Zip(to.Rows, static (row, other) => double.Abs(row.Part - other.Part)).Sum(identity) / 2d) : 1f;

    // --- [APPORTIONMENT]

    public Fin<Seq<int>> Apportioned(int total, bool requireEveryShare = true) {
        int positive = Rows.Filter(static row => row.Part > 0d).Count;
        int least = total >= positive || requireEveryShare ? 1 : 0;
        Seq<int> start = Rows.Map(row => row.Part > 0d ? int.Max(least, (int)double.Floor(row.Part * total)) : 0).Strict();
        int missing = total - start.Sum(identity);
        return Fault.Unless(total >= positive * least, EditingReason.Unfit, total)
            .Map(_ => toSeq(Range(0, int.Abs(missing))).Fold(start, (given, _) => Stepped(given, int.Sign(missing))));

        Seq<int> Stepped(Seq<int> given, int step) {
            int chosen = given.Map(static (count, at) => (Count: count, At: at)).Filter(row => Rows[row.At].Part > 0d && row.Count + step >= least)
                .MaxBy(row => step * (Rows[row.At].Part * total - row.Count)).At;
            return given.Map((count, at) => at == chosen ? count + step : count).Strict();
        }
    }
}
