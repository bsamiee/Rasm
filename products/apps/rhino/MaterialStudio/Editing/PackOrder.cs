using Rasm.Editing.Values;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PackOrder(int Units, double PerSquareMeter) {
    public int Size { get; init; } = 500;
    public int Open { get; init; } = 3;
    public double Breakage { get; init; } = 0.05;
    public UnitsNet.Length Lift { get; init; } = UnitsNet.Length.FromMeters(1.5);

    internal int Needed => Units + (int)double.Ceiling(Units * Breakage);

    internal (UnitsNet.Length Along, UnitsNet.Length Up) Reach {
        get {
            double area = Size * Open / PerSquareMeter;
            double up = double.Min(double.Sqrt(area), Lift.Meters.ToDouble());
            return (UnitsNet.Length.FromMeters(area / up), UnitsNet.Length.FromMeters(up));
        }
    }

    internal Fin<(Seq<int> Packs, Shares Mix, int Spare)> Bought(Shares mix)
        => from packs in mix.Apportioned(int.Max(mix.Rows.Filter(static row => row.Part > 0d).Count, (int)double.Ceiling((double)Needed / Size)))
           from bought in Shares.Of(packs.Map(static count => (double)count).Strict())
           select (packs, bought, packs.Sum(identity) * Size - Needed);
}
