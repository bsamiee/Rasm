namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Share(double Weight, double Part) {
    public bool Held { get; init; }
    internal double Remembered { get; init; }

    internal double Proportion => Weight > 0d ? Weight : Remembered;
}

public sealed record Shares : IInterpolated<Shares> {
    private readonly double _total;

    public Seq<Share> Rows { get; }

    private Shares(Seq<Share> rows, double total) => (Rows, _total) = (rows.Strict(), total);

    public Seq<double> Weights => Rows.Map(static row => row.Weight);
    public Seq<double> Edges => Rows.Scan(0d, static (sum, row) => double.Min(1d, sum + row.Part)).Strict();

    [MethodShape]
    public static Fin<Shares> Of(Seq<double> weights)
        => from present in Fault.Unless(!weights.IsEmpty, EditingReason.Missing, nameof(weights))
           from valid in weights.Traverse(static weight => Fault.Unless(weight is >= 0d and < double.PositiveInfinity, EditingReason.Range, weight)).As()
           let total = weights.Sum(identity)
           from finite in Fault.Unless(double.IsFinite(total), EditingReason.Range, weights)
           select total > 0d
               ? new Shares(weights.Map(weight => new Share(weight, weight / total)), total)
               : new Shares(weights.Map(_ => new Share(1d, 1d / weights.Count)), weights.Count);

    private Shares Filled(Seq<Share> rows, Func<Share, bool> keeps, Option<(int Index, double Part)> edit = default) {
        Seq<Share> others = rows.Choose((at, row) => edit.Exists(change => change.Index == at) ? None : Some(row));
        (double taken, double weights, double proportions, int count) = others.Fold((Taken: 0d, Weight: 0d, Proportion: 0d, Count: 0),
            (sum, row) => keeps(row) ? sum with { Taken = sum.Taken + row.Weight }
                : (sum.Taken, sum.Weight + row.Weight, sum.Proportion + row.Proportion, sum.Count + 1));
        double free = Left(taken);
        double assigned = edit.Map(change => count is 0 ? free : double.Min(change.Part * _total, free)).IfNone(0d);
        double left = Left(taken + assigned);
        return new(rows.Map((row, at) => edit.Exists(change => change.Index == at) ? Weighed(row, assigned) : keeps(row) ? row : Given(row)), _total);

        Share Given(Share row) {
            double weight = left * (weights > 0d ? row.Weight / weights : proportions > 0d ? row.Proportion / proportions : 1d / count);
            return Weighed(row, weight) with { Remembered = weight > 0d ? 0d : row.Proportion };
        }
    }

    private Share Weighed(Share row, double weight) => row with { Weight = weight, Part = weight / _total, Remembered = 0d };
    private double Left(double taken) => _total - taken is var left && left > _total * 1e-12d ? left : 0d;

    // --- [EDITS]

    public Fin<Shares> With(int index, double share)
        => from row in Row(index)
           from valid in Fault.Unless(share is >= 0d and <= 1d, EditingReason.Range, share)
           select Filled(Rows, static other => other.Held, (index, share));

    public Fin<Shares> Added(double share)
        => Fault.Unless(share is >= 0d and <= 1d, EditingReason.Range, share)
            .Map(_ => Filled(Rows.Add(new Share(0d, 0d)), Kept(Rows), (Rows.Count, share)));

    public Fin<Shares> Without(int index)
        => from row in Row(index)
           from left in Fault.Unless(Rows.Count > 1, EditingReason.Missing, index)
           let rest = Rows.Omitted(index)
           select Filled(rest, Kept(rest));

    public Fin<Shares> Moved(int index, int to)
        => from row in Row(index)
           from place in Row(to)
           select new Shares(Rows.Relocated(index, to), _total);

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

    private static Func<Share, bool> Kept(Seq<Share> others) => others.Exists(static row => !row.Held) ? static row => row.Held : static _ => false;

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
        return Fault.Unless(total >= positive * least, EditingReason.Unfit, total).Map(_ => {
            Seq<int> start = Rows.Map(row => row.Part > 0d ? int.Max(least, (int)double.Floor(row.Part * total)) : 0).Strict();
            int missing = (int)(total - start.Sum(static count => (long)count));
            int step = int.Sign(missing);
            return missing is 0 ? start : toSeq(Enumerable.Range(0, int.Abs(missing)).Aggregate(start.Map(Ranked).ToImmutableSortedSet(), (pending, _) => {
                (double Cost, int Index, int Count) first = pending.Min;
                return pending.Remove(first).Add(Ranked(first.Count + step, first.Index));
            }).OrderBy(static row => row.Index).Select(static row => row.Count)).Strict();

            (double Cost, int Index, int Count) Ranked(int count, int index)
                => (Rows[index].Part > 0d && (step > 0 || count > least) ? step * (count - Rows[index].Part * total) : double.PositiveInfinity, index, count);
        });
    }
}
