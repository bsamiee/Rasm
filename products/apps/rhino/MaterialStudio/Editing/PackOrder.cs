using Rasm.Editing.Values;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PackOrder {
    public int Size { get; init; } = 500;
    public int Open { get; init; } = 3;
    public double Breakage { get; init; } = 0.05;
    public UnitsNet.Length Lift { get; init; } = UnitsNet.Length.FromMeters(1.5);

    private int Needed(int units) => units + (int)double.Ceiling(units * Breakage);

    internal (int Packs, int Spare) Blended(int units) {
        int packs = (int)double.Ceiling((double)Needed(units) / Size);
        return (packs, packs * Size - Needed(units));
    }

    internal Fin<(Seq<int> Packs, Shares Mix, int Spare)> Sorted(Shares mix, int units)
        => from packs in mix.Apportioned(int.Max(mix.Rows.Filter(static row => row.Part > 0d).Count, Blended(units).Packs))
           from bought in Shares.Of(packs.Map(static count => (double)count).Strict())
           select (packs, bought, packs.Sum(identity) * Size - Needed(units));

    internal (UnitsNet.Length Along, UnitsNet.Length Up) Reach(double perSquareMeter) {
        double area = Size * Open / perSquareMeter;
        double up = double.Min(double.Sqrt(area), Lift.Meters.ToDouble());
        return (UnitsNet.Length.FromMeters(area / up), UnitsNet.Length.FromMeters(up));
    }
}
