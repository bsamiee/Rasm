using Rasm.Drafting.Sheets;
using System.Collections.Generic;
using UnitsNet;

namespace Rasm.Drafting.Linework;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineWidth : IComparable<LineWidth> {
    private static class StepIndex {
        internal static readonly FrozenDictionary<LineWidth, int> s_map = Items.Index().ToFrozenDictionary(static row => row.Item, static row => row.Index);
    }

    public static readonly LineWidth Width013 = new(UnitsNet.Length.FromMillimeters(0.13m));
    public static readonly LineWidth Width018 = new(UnitsNet.Length.FromMillimeters(0.18m));
    public static readonly LineWidth Width025 = new(UnitsNet.Length.FromMillimeters(0.25m));
    public static readonly LineWidth Width035 = new(UnitsNet.Length.FromMillimeters(0.35m));
    public static readonly LineWidth Width050 = new(UnitsNet.Length.FromMillimeters(0.5m));
    public static readonly LineWidth Width070 = new(UnitsNet.Length.FromMillimeters(0.7m));
    public static readonly LineWidth Width100 = new(UnitsNet.Length.FromMillimeters(1m));
    public static readonly LineWidth Width140 = new(UnitsNet.Length.FromMillimeters(1.4m));
    public static readonly LineWidth Width200 = new(UnitsNet.Length.FromMillimeters(2m));

    public UnitsNet.Length Width { get; }

    public UnitsNet.Length MinimumGap => UnitMath.Max(Width * 2, UnitsNet.Length.FromMillimeters(0.7m));

    public Option<LineWidth> Shift(int steps) => StepIndex.s_map[this] + steps is >= 0 and var index && index < Items.Count ? Items[index] : None;

    internal LineWidth At(int steps) => Items[StepIndex.s_map[this] + steps];

    internal static QuantityValue Ratio(UnitsNet.Length left, UnitsNet.Length right) => UnitMath.Max(left, right) / UnitMath.Min(left, right);

    public static Option<LineWidth> Nearest(UnitsNet.Length width)
        => DraftingConvention.Positive(width) ? Optional(Items.MinBy(line => Ratio(line.Width, width))) : None;

    public int CompareTo(LineWidth? other) => other is null ? 1 : Width.CompareTo(other.Width);

    public static bool operator <(LineWidth? left, LineWidth? right) => Comparer<LineWidth>.Default.Compare(left, right) < 0;
    public static bool operator <=(LineWidth? left, LineWidth? right) => Comparer<LineWidth>.Default.Compare(left, right) <= 0;
    public static bool operator >(LineWidth? left, LineWidth? right) => Comparer<LineWidth>.Default.Compare(left, right) > 0;
    public static bool operator >=(LineWidth? left, LineWidth? right) => Comparer<LineWidth>.Default.Compare(left, right) >= 0;
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineWeight {
    public static readonly LineWeight Narrow = new(steps: -2);
    public static readonly LineWeight Medium = new(steps: -1);
    public static readonly LineWeight Wide = new(steps: 0);
    public static readonly LineWeight ExtraWide = new(steps: 2);

    public int Steps { get; }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineGroup {
    public static readonly LineGroup Group025 = new(LineWidth.Width025);
    public static readonly LineGroup Group035 = new(LineWidth.Width035);
    public static readonly LineGroup Group050 = new(LineWidth.Width050);
    public static readonly LineGroup Group070 = new(LineWidth.Width070);
    public static readonly LineGroup Group100 = new(LineWidth.Width100);

    public LineWidth Wide { get; }

    public (Angle Angle, UnitsNet.Length Spacing) Hatching => (Angle.FromDegrees(45), Width(LineRole.Hatching.Weight).Width * 10);

    public (Angle Angle, UnitsNet.Length Spacing) HatchingFor(UnitsNet.Length span, Option<Angle> angle = default) {
        LineWidth pen = Width(LineRole.Hatching.Weight);
        (Angle standardAngle, UnitsNet.Length spacing) = Hatching;
        return (angle.Filter(static value => QuantityValue.IsFinite(value.Value)).IfNone(standardAngle),
            DraftingConvention.Positive(span) ? UnitMath.Clamp(span / 20, pen.MinimumGap, spacing * 4) : spacing);
    }

    public LineWidth Width(LineWeight weight) => Wide.At(weight.Steps);

    public StrokeStyle Stroke(LineRole role) => new(role.Type, Width(role.Weight), role.Cap);

    public Seq<StrokeStyle> StandardStrokes() {
        LineWidth narrow = Width(LineWeight.Narrow);
        return (toSeq(LineType.Items).Map(type => new StrokeStyle(type, narrow, LineCap.Butt))
            + toSeq(LineRole.Items).Map(Stroke).Filter(static style => !style.IsContinuous)).Distinct();
    }

    public static LineGroup ForSheet(SheetSize size) => size.Sides.Long <= SheetSize.Standard.A2.Sides.Long ? Group050 : Group070;

    public static Option<LineGroup> Nearest(UnitsNet.Length wide)
        => DraftingConvention.Positive(wide) ? Optional(Items.MinBy(group => LineWidth.Ratio(group.Wide.Width, wide))) : None;
}
