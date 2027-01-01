using System.Collections.Generic;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Linework;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LineWidth : IComparable<LineWidth> {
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

    private LineWidth(UnitsNet.Length width) => Width = width;

    public UnitsNet.Length MinimumGap => Spacing(Width);

    [MethodShape]
    public static Fin<LineWidth> Validated(UnitsNet.Length width)
        => Fault.Unless(SheetBounds.Positive(width), DraftingReason.Range, width).Map(_ => new LineWidth(width));

    public Option<LineWidth> Shift(int steps)
        => Series.IndexOf(this) is >= 0 and var at && (long)at + steps is >= 0 and var next && next < Series.Length ? Series[(int)next] : None;

    public static Option<LineWidth> Nearest(UnitsNet.Length width) => Nearest(width, Series, static line => line.Width);

    internal static Option<T> Nearest<T>(UnitsNet.Length width, IEnumerable<T> series, Func<T, UnitsNet.Length> measure) where T : class
        => SheetBounds.Positive(width) ? Optional(series.MinBy(item => {
            UnitsNet.Length candidate = measure(item);
            return UnitMath.Max(candidate, width) / UnitMath.Min(candidate, width);
        })) : None;

    internal static UnitsNet.Length Spacing(UnitsNet.Length width) => UnitMath.Max(width * 2, Width070.Width);

    public int CompareTo(LineWidth? other) => other is null ? 1 : Width.CompareTo(other.Width);

    public static bool operator <(LineWidth? left, LineWidth? right) => Comparer<LineWidth>.Default.Compare(left, right) < 0;
    public static bool operator <=(LineWidth? left, LineWidth? right) => Comparer<LineWidth>.Default.Compare(left, right) <= 0;
    public static bool operator >(LineWidth? left, LineWidth? right) => Comparer<LineWidth>.Default.Compare(left, right) > 0;
    public static bool operator >=(LineWidth? left, LineWidth? right) => Comparer<LineWidth>.Default.Compare(left, right) >= 0;
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineWeight {
    public static readonly LineWeight Fine = new();
    public static readonly LineWeight Narrow = new();
    public static readonly LineWeight Medium = new();
    public static readonly LineWeight Wide = new();
    public static readonly LineWeight ExtraWide = new();
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class LineRole {
    public static readonly LineRole Outline = Construction(LineType.Continuous, LineWeight.Wide, "2.3");
    public static readonly LineRole Hidden = Construction(LineType.Dashed, LineWeight.Narrow, "1.3");
    public static readonly LineRole Cut = Construction(LineType.Continuous, LineWeight.ExtraWide, "3.1");
    public static readonly LineRole HatchedCut = Construction(LineType.Continuous, LineWeight.Wide, "2.1");
    public static readonly LineRole InFront = Construction(LineType.LongDashedDotted, LineWeight.Wide, "2.2");
    public static readonly LineRole HiddenInFront = Construction(LineType.LongDashedDoubleDotted, LineWeight.Wide, "2.1");
    public static readonly LineRole Tangent = new(LineType.Continuous, LineWeight.Narrow, Publication.Iso128Part24.At("Table 1, 01.1.1"));
    public static readonly LineRole Phantom = Construction(LineType.LongDashedDoubleDotted, LineWeight.Narrow, "1.1");
    public static readonly LineRole Excluded = Construction(LineType.Dotted, LineWeight.Narrow, "1.1");
    public static readonly LineRole Reinforcement = Construction(LineType.Continuous, LineWeight.ExtraWide, "3.2");

    public static readonly LineRole MaterialBoundary = Construction(LineType.Continuous, LineWeight.Narrow, "1.1");
    public static readonly LineRole Hatching = Construction(LineType.Continuous, LineWeight.Fine, "1.2");
    public static readonly LineRole Opening = Construction(LineType.Continuous, LineWeight.Narrow, "1.3");
    public static readonly LineRole Dimension = Construction(LineType.Continuous, LineWeight.Narrow, "1.8");
    public static readonly LineRole Break = Construction(LineType.Continuous, LineWeight.Narrow, "1.14");
    public static readonly LineRole Center = Construction(LineType.LongDashedDotted, LineWeight.Narrow, "1.2");
    public static readonly LineRole CuttingPlane = Construction(LineType.LongDashedDotted, LineWeight.Wide, "2.1");
    public static readonly LineRole Reference = Construction(LineType.LongDashedDotted, LineWeight.ExtraWide, "3.1");
    public static readonly LineRole ContractBoundary = Construction(LineType.LongDashedDotted, LineWeight.ExtraWide, "3.3");
    public static readonly LineRole Border = new(LineType.Continuous, LineWeight.ExtraWide, Publication.Ncs.At("UDS 4.2"));

    public LineType Type { get; }
    public LineWeight Weight { get; }
    public Clause Source { get; }

    private static LineRole Construction(LineType type, LineWeight weight, string clause) => new(type, weight, Publication.Iso128Part23.At($"Table 1, {type.Key}.{clause}"));
}

public sealed record LineGroup {
    public static readonly LineGroup Group025 = Iso(LineWidth.Width025);
    public static readonly LineGroup Group035 = Iso(LineWidth.Width035);
    public static readonly LineGroup Group050 = Iso(LineWidth.Width050);
    public static readonly LineGroup Group070 = Iso(LineWidth.Width070);
    public static readonly LineGroup Group100 = Iso(LineWidth.Width100);

    public static Seq<LineGroup> Iso128 { get; } = [Group025, Group035, Group050, Group070, Group100];

    private static readonly LineWidth s_thin = LineWidth.Validated(UnitsNet.Length.FromMillimeters(0.3m)).ThrowIfFail();
    private static readonly LineWidth s_thick = LineWidth.Validated(UnitsNet.Length.FromMillimeters(0.6m)).ThrowIfFail();

    public static readonly LineGroup Asme = new(s_thin, s_thin, s_thin, s_thick, s_thick) { Source = Publication.AsmeY14Part2.At("2.1") };

    public static readonly LineGroup Ncs = new(
        LineWidth.Width018, LineWidth.Width025, LineWidth.Width035, LineWidth.Width050, LineWidth.Width070,
        HashMap((LineRole.Outline, LineWeight.Medium), (LineRole.Cut, LineWeight.Wide))) { Source = Publication.Ncs.At("UDS 4.2, Lines") };

    public LineWidth Fine { get; }
    public LineWidth Narrow { get; }
    public LineWidth Medium { get; }
    public LineWidth Wide { get; }
    public LineWidth ExtraWide { get; }
    public HashMap<LineRole, LineWeight> Weights { get; }
    public Option<Clause> Source { get; private init; }

    private LineGroup(LineWidth fine, LineWidth narrow, LineWidth medium, LineWidth wide, LineWidth extraWide, HashMap<LineRole, LineWeight> weights = default)
        => (Fine, Narrow, Medium, Wide, ExtraWide, Weights) = (fine, narrow, medium, wide, extraWide, weights);

    [MethodShape]
    public static Fin<LineGroup> Validated(
        LineWidth fine, LineWidth narrow, LineWidth medium, LineWidth wide, LineWidth extraWide, HashMap<LineRole, LineWeight> weights = default)
        => Fault.Unless(fine <= narrow && narrow <= medium && medium <= wide && wide <= extraWide, DraftingReason.Order, (fine, narrow, medium, wide, extraWide))
            .Map(_ => new LineGroup(fine, narrow, medium, wide, extraWide, weights));

    public LineWidth Width(LineWeight weight) => weight.Map(fine: Fine, narrow: Narrow, medium: Medium, wide: Wide, extraWide: ExtraWide);
    public StrokeStyle Stroke(LineRole role) => new(role.Type, Width(Weights.Find(role).IfNone(role.Weight)));

    public Seq<StrokeStyle> StandardStrokes()
        => (toSeq(LineType.Items).Map(type => new StrokeStyle(type, Narrow)) + toSeq(LineRole.Items).Map(Stroke).Filter(static style => !style.IsContinuous)).Distinct();

    public static Seq<(UnitsNet.Length Beyond, LineWeight Weight, Ratio Screening)> Receding(UnitsNet.Length first, Option<Ratio> farthest = default) => [
        (UnitsNet.Length.Zero, LineWeight.Wide, Ratio.FromPercent(100)),
        (first, LineWeight.Medium, Ratio.FromPercent(100)),
        (first * 2, LineWeight.Narrow, Ratio.FromPercent(100)),
        (first * 4, LineWeight.Fine, farthest.IfNone(Ratio.FromPercent(50))),
    ];

    public HatchFill.Lined Hatching(UnitsNet.Length span = default, Option<Angle> angle = default) {
        LineWidth pen = Stroke(LineRole.Hatching).Width;
        UnitsNet.Length spacing = pen.Width * 10;
        return HatchFill.Lined.Ruled(
            angle.Filter(static value => QuantityValue.IsFinite(value.Value)).IfNone(Angle.FromDegrees(45)),
            SheetBounds.Positive(span) ? UnitMath.Clamp(span / 20, pen.MinimumGap, spacing * 4) : spacing,
            [(UnitsNet.Length.Zero, [])], pen);
    }

    public static Option<LineGroup> Nearest(UnitsNet.Length wide) => LineWidth.Nearest(wide, Iso128, static group => group.Wide.Width);

    private static LineGroup Iso(LineWidth wide) {
        int at = LineWidth.Series.IndexOf(wide);
        LineWidth narrow = LineWidth.Series[at - 2];
        return new(narrow, narrow, LineWidth.Series[at - 1], wide, LineWidth.Series[at + 2]) { Source = Publication.Iso128Part23.At("Table 2") };
    }
}
