using System.ComponentModel;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Linework;

// --- [TYPES] ---------------------------------------------------------------------------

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

    public IterableNE<UnitsNet.Length> Pattern(LineWidth width, bool rounded = false) => _pattern.Map(multiple => width.Width * Drawn(multiple, rounded));

    private static QuantityValue Drawn(QuantityValue multiple, bool rounded)
        => (rounded, multiple > QuantityValue.Zero && multiple <= QuantityValue.One) switch {
            (false, _) => multiple,
            (true, true) => QuantityValue.Zero,
            (true, false) => multiple - 1,
        };

    [Description("Factor on a dash pattern that ends a line of this many periods on a mark of this share of a period. Without a mark the line holds whole periods")]
    public static double Fit(double periods, double mark = 0d, int minimum = 1) {
        double shorter = double.Max(double.Floor(periods - mark), mark > 0d ? minimum : int.Max(minimum, 1)) + mark;
        double longer = shorter + 1d;
        return periods / (periods * periods <= shorter * longer ? shorter : longer);
    }

    public UnitsNet.Length Period(LineWidth width, bool rounded = false)
        => IsContinuous ? UnitsNet.Length.Zero : width.Width * _pattern.Fold(QuantityValue.Zero, (total, multiple) => total + QuantityValue.Abs(Drawn(multiple, rounded)));
}

public sealed record StrokeStyle(LineType Type, LineWidth Width) {
    private static readonly Ratio s_full = Ratio.FromPercent(100);

    [Description("Ends each dash in a half circle, with the dashes shortened by a width so that they keep their drawn length. Square ends without it")]
    public bool Rounded { get; init; }
    public Ratio Screening { get; init => field = UnitMath.Clamp(value, Ratio.Zero, s_full); } = s_full;
    public Ratio Transparency { get; init => field = UnitMath.Clamp(value, Ratio.Zero, s_full); } = Ratio.Zero;

    public static implicit operator StrokeStyle(LineWidth width) => new(LineType.Continuous, width);

    public bool IsContinuous => Type.IsContinuous;
    public IterableNE<UnitsNet.Length> Pattern => Type.Pattern(Width, Rounded);
    public UnitsNet.Length Period => Type.Period(Width, Rounded);

    public IterableNE<UnitsNet.Length> PatternAt(DrawingScale scale) => Pattern.Map(scale.ToModel);

    [Description("Factor on the pattern that lets a line of this span open and close on its first mark, or a closed one hold whole periods")]
    public Option<QuantityValue> FitScale(UnitsNet.Length span, int minimumCycles = 1, bool closed = false)
        => !IsContinuous && minimumCycles >= 0 && SheetBounds.Positive(span)
            ? Some(Period).Filter(SheetBounds.Positive).Map(period => (QuantityValue)LineType.Fit(
                (span / period).ToDouble(), closed ? 0d : (UnitMath.Max(UnitsNet.Length.Zero, Pattern.Head) / period).ToDouble(), minimumCycles))
            : None;
}
