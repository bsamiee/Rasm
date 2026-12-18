using System.Collections.Generic;
using UnitsNet;

namespace Rasm.Drafting;

// --- [MODELS] --------------------------------------------------------------------------

// --- [ISO_128_2]

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineWidth : IComparable<LineWidth> {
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

    private static class StepIndex {
        internal static readonly FrozenDictionary<LineWidth, int> s_map = Items.Index().ToFrozenDictionary(static row => row.Item, static row => row.Index);
    }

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

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineCap {
    public static readonly LineCap Butt = new(static multiple => multiple);
    public static readonly LineCap Round = new(static multiple => multiple > QuantityValue.Zero && multiple <= QuantityValue.One ? QuantityValue.Zero : multiple - 1);

    [UseDelegateFromConstructor]
    internal partial QuantityValue Drawn(QuantityValue multiple);
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[ValidationError<DraftingReason>]
public sealed partial class LineType {
    private static readonly QuantityValue s_dot = QuantityValue.FromTerms(1, 2);
    private static readonly QuantityValue s_shortDash = 6;
    private static readonly QuantityValue s_dash = 12;
    private static readonly QuantityValue s_longDash = 24;
    private static readonly QuantityValue s_space = -3;

    public static readonly LineType Continuous = new("01", IterableNE.singleton(s_dash));
    public static readonly LineType Dashed = new("02", Marks(s_dash));
    public static readonly LineType DashedSpaced = new("03", IterableNE.create(s_dash, -18));
    public static readonly LineType LongDashedDotted = new("04", Marks(s_longDash, s_dot));
    public static readonly LineType LongDashedDoubleDotted = new("05", Marks(s_longDash, s_dot, s_dot));
    public static readonly LineType LongDashedTriplicateDotted = new("06", Marks(s_longDash, s_dot, s_dot, s_dot));
    public static readonly LineType Dotted = new("07", Marks(s_dot));
    public static readonly LineType LongDashedShortDashed = new("08", Marks(s_longDash, s_shortDash));
    public static readonly LineType LongDashedDoubleShortDashed = new("09", Marks(s_longDash, s_shortDash, s_shortDash));
    public static readonly LineType DashedDotted = new("10", Marks(s_dash, s_dot));
    public static readonly LineType DoubleDashedDotted = new("11", Marks(s_dash, s_dash, s_dot));
    public static readonly LineType DashedDoubleDotted = new("12", Marks(s_dash, s_dot, s_dot));
    public static readonly LineType DoubleDashedDoubleDotted = new("13", Marks(s_dash, s_dash, s_dot, s_dot));
    public static readonly LineType DashedTriplicateDotted = new("14", Marks(s_dash, s_dot, s_dot, s_dot));
    public static readonly LineType DoubleDashedTriplicateDotted = new("15", Marks(s_dash, s_dash, s_dot, s_dot, s_dot));

    private readonly IterableNE<QuantityValue> _pattern;

    public bool IsContinuous => this == Continuous;

    private static IterableNE<QuantityValue> Marks(QuantityValue first, params Seq<QuantityValue> rest)
        => IterableNE.create(first, s_space.Cons(rest.Bind(static mark => Seq(mark, s_space))).Strict());

    public IterableNE<UnitsNet.Length> Pattern(LineWidth width, LineCap cap) => _pattern.Map(multiple => width.Width * cap.Drawn(multiple));

    public UnitsNet.Length Period(LineWidth width, LineCap cap)
        => IsContinuous ? UnitsNet.Length.Zero : width.Width * _pattern.Fold(QuantityValue.Zero, (total, multiple) => total + QuantityValue.Abs(cap.Drawn(multiple)));
}

// --- [APPLICATIONS]

public sealed record StrokeStyle(LineType Type, LineWidth Width, LineCap Cap) {
    public bool IsContinuous => Type.IsContinuous;
    public IterableNE<UnitsNet.Length> Pattern => Type.Pattern(Width, Cap);
    public UnitsNet.Length Period => Type.Period(Width, Cap);

    public IterableNE<UnitsNet.Length> PatternAt(DrawingScale scale) => Pattern.Map(scale.ToModel);

    public Option<QuantityValue> FitScale(UnitsNet.Length span, int minimumCycles = 1)
        => !IsContinuous && minimumCycles >= 0 && DraftingConvention.Positive(span)
            ? Some(Period).Filter(DraftingConvention.Positive).Map(period => {
                UnitsNet.Length dash = Pattern.Head;
                int minimum = dash > UnitsNet.Length.Zero ? minimumCycles : int.Max(minimumCycles, 1);
                QuantityValue floor = QuantityValue.Round((span - dash) / period, MidpointRounding.ToNegativeInfinity);
                UnitsNet.Length shorter = period * (floor > minimum ? floor : minimum) + dash;
                UnitsNet.Length longer = shorter + period;
                UnitsNet.Area squared = span * span;
                return span / (squared <= shorter * longer ? shorter : longer);
            })
            : None;
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineRole {
    public static readonly LineRole Outline = new(LineType.Continuous, LineWeight.Wide, LineCap.Butt);
    public static readonly LineRole Hidden = new(LineType.Dashed, LineWeight.Narrow, LineCap.Butt);
    public static readonly LineRole Cut = new(LineType.Continuous, LineWeight.ExtraWide, LineCap.Butt);
    public static readonly LineRole Tangent = new(LineType.Continuous, LineWeight.Narrow, LineCap.Butt);
    public static readonly LineRole Hatching = new(LineType.Continuous, LineWeight.Narrow, LineCap.Butt);
    public static readonly LineRole Dimension = new(LineType.Continuous, LineWeight.Narrow, LineCap.Butt);
    public static readonly LineRole Center = new(LineType.LongDashedDotted, LineWeight.Narrow, LineCap.Butt);
    public static readonly LineRole CuttingPlane = new(LineType.LongDashedDotted, LineWeight.Wide, LineCap.Butt);
    public static readonly LineRole Phantom = new(LineType.LongDashedDoubleDotted, LineWeight.Narrow, LineCap.Butt);
    public static readonly LineRole Border = new(LineType.Continuous, LineWeight.ExtraWide, LineCap.Butt);

    public LineType Type { get; }
    public LineWeight Weight { get; }
    public LineCap Cap { get; }
}
