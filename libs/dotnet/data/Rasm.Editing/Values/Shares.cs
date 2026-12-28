namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct Share(double Part, bool Held = false);

public sealed record Shares {
    private Shares(Seq<Share> rows) => Rows = rows;

    public Seq<Share> Rows { get; }

    public static Fin<Shares> Of(Seq<double> weights)
        => from present in Fault.Unless(!weights.IsEmpty, EditingReason.Missing, nameof(weights))
           from valid in weights.Traverse(static weight => Fault.Unless(weight is >= 0d and < double.PositiveInfinity, EditingReason.Range, weight)).As()
           from total in Fault.Unless(double.IsFinite(weights.Sum(identity)), EditingReason.Range, weights)
           select new Shares(Filled(weights.Map(static weight => new Share(weight)).Strict(), static _ => false));

    private static Seq<Share> Filled(Seq<Share> rows, Func<int, bool> stated) {
        double left = double.Max(0d, 1d - rows.Map((row, at) => stated(at) ? row.Part : 0d).Sum(identity));
        Seq<double> giving = rows.Map((row, at) => stated(at) ? 0d : row.Part).Strict();
        int count = rows.Map((_, at) => stated(at) ? 0 : 1).Sum(identity);
        return rows.Map((row, at) => (stated(at), giving.Sum(identity)) switch {
            (true, _) => row,
            (_, 0d) => row with { Part = left / count },
            (_, var sum) => row with { Part = row.Part / sum * left },
        }).Strict();
    }

    // --- [EDITS]

    public Fin<Shares> With(int index, Fraction share) => Row(index).Map(_ => Stated(Rows, index, share));

    public Shares Added(Fraction share) => Stated(Rows.Add(new Share(0d)), Rows.Count, share);

    public Fin<Shares> Without(int index)
        => from row in Row(index)
           from left in Fault.Unless(Rows.Count > 1, EditingReason.Missing, index)
           let rest = (Rows.Take(index) + Rows.Skip(index + 1)).Strict()
           let yields = rest.Exists(static other => !other.Held)
           select new Shares(Filled(rest, at => yields && rest[at].Held));

    public Fin<Shares> Traded(int boundary, double amount)
        => from before in Free(boundary)
           from after in Free(boundary + 1)
           from finite in Fault.Unless(double.IsFinite(amount), EditingReason.Range, amount)
           let moved = double.Clamp(amount, -before.Part, after.Part)
           select new Shares(Rows.Map((row, at) => (at - boundary) switch {
               0 => row with { Part = row.Part + moved },
               1 => row with { Part = row.Part - moved },
               _ => row,
           }).Strict());

    public Fin<Shares> Holding(int index, bool held)
        => Row(index).Map(_ => new Shares(Rows.Map((row, at) => at == index ? row with { Held = held } : row).Strict()));

    private static Shares Stated(Seq<Share> rows, int index, double share) {
        double kept = rows.Map((row, at) => at != index && row.Held ? row.Part : 0d).Sum(identity);
        bool yields = rows.Map((row, at) => at != index && !row.Held).Exists(identity);
        double part = double.Clamp(yields ? share : 1d, 0d, double.Max(0d, 1d - kept));
        return new Shares(Filled(rows.Map((row, at) => at == index ? row with { Part = part } : row).Strict(), at => at == index || rows[at].Held));
    }

    private Fin<Share> Row(int index)
        => Fault.Unless(index >= 0 && index < Rows.Count, EditingReason.Missing, index).Map(_ => Rows[index]);

    private Fin<Share> Free(int index)
        => from row in Row(index)
           from free in Fault.Unless(!row.Held, EditingReason.ReadOnly, index)
           select row;

    // --- [APPORTIONMENT]

    public Fin<Seq<int>> Apportioned(int total) {
        Seq<int> start = Rows.Map(row => row.Part > 0d ? int.Max(1, (int)double.Floor(row.Part * total)) : 0).Strict();
        int missing = total - start.Sum(identity);
        return Fault.Unless(total >= Rows.Count(static row => row.Part > 0d), EditingReason.Unfit, total)
            .Map(_ => toSeq(Range(0, int.Abs(missing))).Fold(start, (given, _) => Stepped(given, int.Sign(missing))));

        Seq<int> Stepped(Seq<int> given, int step) {
            int chosen = given.Map((count, at) => (Count: count, At: at)).Filter(row => row.Count + step > 0 && Rows[row.At].Part > 0d)
                .MaxBy(row => step * (Rows[row.At].Part * total - row.Count)).At;
            return given.Map((count, at) => at == chosen ? count + step : count).Strict();
        }
    }
}
