using UnitsNet;

namespace Rasm.Drafting.Linework;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineCap {
    public static readonly LineCap Butt = new(static multiple => multiple);
    public static readonly LineCap Round = new(static multiple => multiple > QuantityValue.Zero && multiple <= QuantityValue.One ? QuantityValue.Zero : multiple - 1);

    [UseDelegateFromConstructor]
    internal partial QuantityValue Drawn(QuantityValue multiple);
}

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
[ValidationError<Fault<DraftingReason>>]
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

    public Clause Source => Publication.Iso128Part20.At($"Table 1, No. {Key}");
    public bool IsContinuous => this == Continuous;

    private static IterableNE<QuantityValue> Marks(QuantityValue first, params Seq<QuantityValue> rest)
        => IterableNE.create(first, s_space.Cons(rest.Bind(static mark => Seq(mark, s_space))).Strict());

    public IterableNE<UnitsNet.Length> Pattern(LineWidth width, LineCap cap) => _pattern.Map(multiple => width.Width * cap.Drawn(multiple));

    public UnitsNet.Length Period(LineWidth width, LineCap cap)
        => IsContinuous ? UnitsNet.Length.Zero : width.Width * _pattern.Fold(QuantityValue.Zero, (total, multiple) => total + QuantityValue.Abs(cap.Drawn(multiple)));
}
