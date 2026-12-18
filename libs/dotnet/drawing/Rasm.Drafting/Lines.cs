using UnitsNet;

namespace Rasm.Drafting;

// --- [MODELS] --------------------------------------------------------------------------

// --- [ISO_128_2]

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineWidth {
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
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineWeight {
    public static readonly LineWeight Narrow = new(steps: -2);
    public static readonly LineWeight Medium = new(steps: -1);
    public static readonly LineWeight Wide = new(steps: 0);
    public static readonly LineWeight ExtraWide = new(steps: 2);

    internal int Steps { get; }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineGroup {
    private static readonly LineWidth[] s_widths = [.. LineWidth.Items.OrderBy(static line => line.Width)];
    private static readonly FrozenDictionary<LineWidth, int> s_positions = s_widths.Index().ToFrozenDictionary(static row => row.Item, static row => row.Index);

    public static readonly LineGroup Group025 = new(LineWidth.Width025);
    public static readonly LineGroup Group035 = new(LineWidth.Width035);
    public static readonly LineGroup Group050 = new(LineWidth.Width050);
    public static readonly LineGroup Group070 = new(LineWidth.Width070);
    public static readonly LineGroup Group100 = new(LineWidth.Width100);

    private readonly LineWidth _wide;
    public (Angle Angle, UnitsNet.Length Spacing) Hatching => (Angle.FromDegrees(45), Stroke(LineRole.Hatching).Width.Width * 10);
    public LineWidth Width(LineWeight weight) => s_widths[s_positions[_wide] + weight.Steps];

    public StrokeStyle Stroke(LineRole role) => new(role.Type, Width(role.Weight), role.Cap);

    public Seq<StrokeStyle> StandardStrokes() {
        LineWidth narrow = Width(LineWeight.Narrow);
        return (toSeq(LineType.Items).Map(type => new StrokeStyle(type, narrow, LineCap.Butt))
            + toSeq(LineRole.Items).Map(Stroke).Filter(static style => !style.IsContinuous)).Distinct();
    }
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
    private static readonly IterableNE<QuantityValue> s_dot = Element(QuantityValue.FromTerms(1, 2));
    private static readonly IterableNE<QuantityValue> s_shortDash = Element(6);
    private static readonly IterableNE<QuantityValue> s_dash = Element(12);
    private static readonly IterableNE<QuantityValue> s_longDash = Element(24);

    public static readonly LineType Continuous = new("01", IterableNE.singleton(s_dash.Head));
    public static readonly LineType Dashed = new("02", s_dash);
    public static readonly LineType DashedSpaced = new("03", Element(s_dash.Head, space: 18));
    public static readonly LineType LongDashedDotted = new("04", s_longDash + s_dot);
    public static readonly LineType LongDashedDoubleDotted = new("05", s_longDash + s_dot + s_dot);
    public static readonly LineType LongDashedTriplicateDotted = new("06", s_longDash + s_dot + s_dot + s_dot);
    public static readonly LineType Dotted = new("07", s_dot);
    public static readonly LineType LongDashedShortDashed = new("08", s_longDash + s_shortDash);
    public static readonly LineType LongDashedDoubleShortDashed = new("09", s_longDash + s_shortDash + s_shortDash);
    public static readonly LineType DashedDotted = new("10", s_dash + s_dot);
    public static readonly LineType DoubleDashedDotted = new("11", s_dash + s_dash + s_dot);
    public static readonly LineType DashedDoubleDotted = new("12", s_dash + s_dot + s_dot);
    public static readonly LineType DoubleDashedDoubleDotted = new("13", s_dash + s_dash + s_dot + s_dot);
    public static readonly LineType DashedTriplicateDotted = new("14", s_dash + s_dot + s_dot + s_dot);
    public static readonly LineType DoubleDashedTriplicateDotted = new("15", s_dash + s_dash + s_dot + s_dot + s_dot);

    private readonly IterableNE<QuantityValue> _pattern;

    private static IterableNE<QuantityValue> Element(QuantityValue length, int space = 3) => IterableNE.create(length, -space);

    public IterableNE<UnitsNet.Length> Pattern(LineWidth width, LineCap cap) => _pattern.Map(multiple => width.Width * cap.Drawn(multiple));
}

// --- [APPLICATIONS]

public sealed record StrokeStyle(LineType Type, LineWidth Width, LineCap Cap) {
    public bool IsContinuous => Type == LineType.Continuous;
    public IterableNE<UnitsNet.Length> Pattern => Type.Pattern(Width, Cap);
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineRole {
    public static readonly LineRole Outline = new(LineType.Continuous, LineWeight.Wide, LineCap.Butt);
    public static readonly LineRole Hidden = new(LineType.Dashed, LineWeight.Narrow, LineCap.Butt);
    public static readonly LineRole Cut = new(LineType.Continuous, LineWeight.ExtraWide, LineCap.Butt);
    public static readonly LineRole Tangent = new(LineType.Continuous, LineWeight.Narrow, LineCap.Butt);
    public static readonly LineRole Hatching = new(LineType.Continuous, LineWeight.Narrow, LineCap.Butt);

    public LineType Type { get; }
    public LineWeight Weight { get; }
    public LineCap Cap { get; }
}
