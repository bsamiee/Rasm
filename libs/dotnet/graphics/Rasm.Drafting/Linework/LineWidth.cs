using Rasm.Drafting.Sheets;
using System.Collections.Generic;
using UnitsNet;

namespace Rasm.Drafting.Linework;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LineWidth : IComparable<LineWidth> {
    private LineWidth(UnitsNet.Length width) => Width = width;

    public static readonly LineWidth Width013 = new(UnitsNet.Length.FromMillimeters(0.13m));
    public static readonly LineWidth Width018 = new(UnitsNet.Length.FromMillimeters(0.18m));
    public static readonly LineWidth Width025 = new(UnitsNet.Length.FromMillimeters(0.25m));
    public static readonly LineWidth Width035 = new(UnitsNet.Length.FromMillimeters(0.35m));
    public static readonly LineWidth Width050 = new(UnitsNet.Length.FromMillimeters(0.5m));
    public static readonly LineWidth Width070 = new(UnitsNet.Length.FromMillimeters(0.7m));
    public static readonly LineWidth Width100 = new(UnitsNet.Length.FromMillimeters(1m));
    public static readonly LineWidth Width140 = new(UnitsNet.Length.FromMillimeters(1.4m));
    public static readonly LineWidth Width200 = new(UnitsNet.Length.FromMillimeters(2m));

    public static ImmutableArray<LineWidth> Series { get; } = [Width013, Width018, Width025, Width035, Width050, Width070, Width100, Width140, Width200];
    public static Clause Source { get; } = Publication.Iso128Part20.At("4.1");

    public UnitsNet.Length Width { get; }

    public UnitsNet.Length MinimumGap => UnitMath.Max(Width * 2, UnitsNet.Length.FromMillimeters(0.7m));

    [MethodShape]
    public static Fin<LineWidth> Validated(UnitsNet.Length width)
        => Fault.Unless(SheetBounds.Positive(width), DraftingReason.Range, width).Map(_ => new LineWidth(width));

    public Option<LineWidth> Shift(int steps)
        => Series.IndexOf(this) is >= 0 and var at && (long)at + steps is >= 0 and var next && next < Series.Length ? Series[(int)next] : None;

    internal static QuantityValue Ratio(UnitsNet.Length left, UnitsNet.Length right) => UnitMath.Max(left, right) / UnitMath.Min(left, right);

    public static Option<LineWidth> Nearest(UnitsNet.Length width)
        => SheetBounds.Positive(width)
            ? Optional(Series.MinBy(line => Ratio(line.Width, width)))
            : None;

    public int CompareTo(LineWidth? other) => other is null ? 1 : Width.CompareTo(other.Width);

    public static bool operator <(LineWidth? left, LineWidth? right) => Comparer<LineWidth>.Default.Compare(left, right) < 0;
    public static bool operator <=(LineWidth? left, LineWidth? right) => Comparer<LineWidth>.Default.Compare(left, right) <= 0;
    public static bool operator >(LineWidth? left, LineWidth? right) => Comparer<LineWidth>.Default.Compare(left, right) > 0;
    public static bool operator >=(LineWidth? left, LineWidth? right) => Comparer<LineWidth>.Default.Compare(left, right) >= 0;
}
