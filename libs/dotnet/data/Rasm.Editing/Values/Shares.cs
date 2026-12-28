namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Shares {
    private Shares(Seq<double> parts) => Parts = parts;

    public Seq<double> Parts { get; }

    public static Fin<Shares> Of(Seq<double> weights)
        => from present in Fault.Unless(!weights.IsEmpty, EditingReason.Missing, nameof(weights))
           from valid in weights.Traverse(static weight => Fault.Unless(weight is >= 0d and < double.PositiveInfinity, EditingReason.Range, weight)).As()
           from total in Fault.Unless(double.IsFinite(weights.Sum(identity)), EditingReason.Range, weights)
           select new Shares(Spread(weights, 1d));

    private static Seq<double> Spread(Seq<double> weights, double total)
        => weights.Sum(identity) switch {
            0d => weights.Map(_ => total / weights.Count).Strict(),
            var sum => weights.Map(weight => weight / sum * total).Strict(),
        };

    // --- [EDITS]

    public Fin<Shares> With(int index, Fraction share)
        => Held(index).Map(_ => Parts.Count is 1 ? this : Joined(index, share, Spread(Parts.Filter((_, at) => at != index), share.Complement)));

    public Fin<Shares> Traded(int boundary, double amount)
        => from before in Held(boundary)
           from after in Held(boundary + 1)
           from finite in Fault.Unless(double.IsFinite(amount), EditingReason.Range, amount)
           let moved = double.Clamp(amount, -before, after)
           select new Shares(Parts.Map((part, at) => (at - boundary) switch { 0 => part + moved, 1 => part - moved, _ => part }).Strict());

    public Shares Added(Fraction share) => Joined(Parts.Count, share, Spread(Parts, share.Complement));

    public Fin<Shares> Without(int index)
        => from held in Held(index)
           from left in Fault.Unless(Parts.Count > 1, EditingReason.Missing, index)
           select new Shares(Spread(Parts.Filter((_, at) => at != index), 1d));

    private Fin<double> Held(int index) => index < 0 ? Fault.Of(EditingReason.Missing, index) : Parts.At(index).ToFin(Fault.Of(EditingReason.Missing, index));

    private static Shares Joined(int index, Fraction share, Seq<double> others) => new((others.Take(index).Add(share) + others.Skip(index)).Strict());

    // --- [APPORTIONMENT]

    public Fin<Seq<int>> Apportioned(int total) {
        Seq<int> start = Parts.Map(part => part > 0d ? int.Max(1, (int)double.Floor(part * total)) : 0).Strict();
        return Fault.Unless(total >= Parts.Count(static part => part > 0d), EditingReason.Unfit, total)
            .Map(_ => toSeq(Range(0, int.Abs(total - start.Sum(identity)))).Fold(start, (given, _) => Stepped(given, int.Sign(total - start.Sum(identity)))));

        Seq<int> Stepped(Seq<int> given, int step) {
            int chosen = given.Map((count, at) => (Count: count, At: at)).Filter(row => row.Count + step > 0 && Parts[row.At] > 0d)
                .MaxBy(row => step * (Parts[row.At] * total - row.Count)).At;
            return given.Map((count, at) => at == chosen ? count + step : count).Strict();
        }
    }
}
