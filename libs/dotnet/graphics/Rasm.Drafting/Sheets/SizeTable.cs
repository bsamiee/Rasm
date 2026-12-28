namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SizeTable<T>(T Value, params Seq<(UnitsNet.Length ShortSideAbove, T Value)> Larger) {
    public T At(SheetSize size) => Larger.Filter(row => size.Sides.Short > row.ShortSideAbove).Last.Map(static row => row.Value).IfNone(Value);

    public static implicit operator SizeTable<T>(T value) => new(value);
}
