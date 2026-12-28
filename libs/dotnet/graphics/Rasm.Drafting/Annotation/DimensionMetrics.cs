using System.ComponentModel;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record TerminatorShape {
    public sealed record Circle(double Radius, bool Filled = true) : TerminatorShape;

    public sealed record Path(Seq<(double Along, double Across)> Vertices, bool Filled) : TerminatorShape;

    public double InwardReach => this switch {
        Circle circle => circle.Radius,
        Path path => double.Max(0d, path.Vertices.Map(static point => point.Along).Max(0d)),
    };
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class Terminator {

    // --- [ISO_129]

    public static readonly Terminator ClosedArrow = new(1, Arrow(Angle.FromDegrees(30), closed: true, filled: true), Iso("5.3"));
    public static readonly Terminator HollowArrow = new(1, Arrow(Angle.FromDegrees(30), closed: true, filled: false), Iso("5.3"));
    public static readonly Terminator OpenArrow = new(1, Arrow(Angle.FromDegrees(30), closed: false, filled: false), Iso("5.3"));
    public static readonly Terminator RightAngleArrow = new(QuantityValue.FromTerms(1, 2), Arrow(Angle.FromDegrees(90), closed: false, filled: false), Iso("5.3"));
    public static readonly Terminator Oblique = new(1, new TerminatorShape.Path([(-0.5d, -0.5d), (0.5d, 0.5d)], Filled: false), Iso("5.3"));
    public static readonly Terminator Dot = new(QuantityValue.FromTerms(1, 2), new TerminatorShape.Circle(0.5d), Iso("5.3"));
    public static readonly Terminator Origin = new(1, new TerminatorShape.Circle(0.5d, Filled: false), Iso("5.3.3"));

    // --- [ASME_Y14]

    public static readonly Terminator SlenderArrow = new(1, new TerminatorShape.Path([(1d, -1d / 6d), (0d, 0d), (1d, 1d / 6d)], Filled: true), Publication.AsmeY14Part2.At("3"));

    public QuantityValue Proportion { get; }
    public TerminatorShape Shape { get; }
    public Clause Source { get; }
    public bool HasLineExtension => this == Oblique;

    public UnitsNet.Length Length(UnitsNet.Length letteringHeight) => letteringHeight * Proportion;

    private static Clause Iso(string number) => Publication.Iso129.At(number);

    private static TerminatorShape.Path Arrow(Angle included, bool closed, bool filled) {
        double half = double.Tan(included.Radians.ToDouble() / 2d);
        Seq<(double Along, double Across)> barbs = [(1d, -half), (0d, 0d), (1d, half)];
        return new(closed && !filled ? barbs.Add(barbs[0]) : barbs, filled);
    }
}

public enum ReadingDirection {
    Aligned,
    Unidirectional,
}

public sealed record DimensionRule {
    private DimensionRule(
        Terminator terminator, ReadingDirection reading, QuantityValue extensionLineWidths,
        Option<UnitsNet.Length> firstOffset = default, Option<UnitsNet.Length> spacing = default)
        => (Terminator, Reading, ExtensionLineWidths, FirstOffset, Spacing) = (terminator, reading, extensionLineWidths, firstOffset, spacing);

    public Terminator Terminator { get; }
    [Description("An aligned text stands along and above its line, a unidirectional one reads from the bottom of the sheet and breaks it")]
    public ReadingDirection Reading { get; }
    public QuantityValue ExtensionLineWidths { get; }
    public Option<UnitsNet.Length> FirstOffset { get; }
    public Option<UnitsNet.Length> Spacing { get; }
    public Option<Clause> Source { get; private init; }

    public static readonly DimensionRule Iso129 = new(Terminator.ClosedArrow, ReadingDirection.Aligned, 8) { Source = Publication.Iso129.At("5.4") };
    public static readonly DimensionRule AsmeY14 = new(
        Terminator.SlenderArrow, ReadingDirection.Unidirectional, 8, UnitsNet.Length.FromMillimeters(10), UnitsNet.Length.FromMillimeters(6)) { Source = Publication.AsmeY14Part5.At("1.7.1.2") };
    public static readonly DimensionRule Ncs = new(
        Terminator.Oblique, ReadingDirection.Aligned, 8,
        UnitsNet.Length.FromInches(QuantityValue.FromTerms(9, 16)), UnitsNet.Length.FromInches(QuantityValue.FromTerms(3, 8))) { Source = Publication.Ncs.At("UDS 4.2, Dimensions") };

    [MethodShape]
    public static Fin<DimensionRule> Validated(
        Terminator terminator, ReadingDirection reading, QuantityValue extensionLineWidths,
        Option<UnitsNet.Length> firstOffset = default, Option<UnitsNet.Length> spacing = default)
        => (Fault.Unless(Enum.IsDefined(reading), DraftingReason.Range, reading),
            Fault.Unless(QuantityValue.IsFinite(extensionLineWidths) && extensionLineWidths >= QuantityValue.Zero, DraftingReason.Range, extensionLineWidths),
            Fault.Unless(firstOffset.ForAll(SheetBounds.Measured) && spacing.ForAll(SheetBounds.Measured), DraftingReason.Range, (firstOffset, spacing)))
            .Apply((_, _, _) => new DimensionRule(terminator, reading, extensionLineWidths, firstOffset, spacing)).As();
}

[Description("Lengths on paper of the dimensions of one style. A style refuses a negative one")]
public sealed record DimensionMetrics(
    Terminator Start, Terminator End, Terminator Leader, UnitsNet.Length ArrowLength, UnitsNet.Length LeaderArrowLength, UnitsNet.Length TextGap,
    UnitsNet.Length ExtensionOffset, UnitsNet.Length ExtensionOverrun, UnitsNet.Length FirstOffset, UnitsNet.Length BaselineSpacing, UnitsNet.Length LeaderLanding) {
    internal Option<UnitsNet.Length> Refused
        => Seq(ArrowLength, LeaderArrowLength, TextGap, ExtensionOffset, ExtensionOverrun, FirstOffset, BaselineSpacing, LeaderLanding).Find(static length => !SheetBounds.Measured(length));

    internal static DimensionMetrics From(DimensionRule rule, LineWidth line, UnitsNet.Length height, UnitsNet.Length stroke, UnitsNet.Length lineSpacing) {
        UnitsNet.Length arrow = rule.Terminator.Length(height);
        UnitsNet.Length extension = line.Width * rule.ExtensionLineWidths;
        UnitsNet.Length spacing = UnitMath.Max(rule.Spacing.IfNone(UnitsNet.Length.Zero), lineSpacing * 2);
        return new(rule.Terminator, rule.Terminator, rule.Terminator, arrow, arrow, stroke * 2, extension, extension, rule.FirstOffset.IfNone(spacing), spacing, stroke * 20);
    }

    public DimensionMetrics Scaled(DrawingScale scale)
        => new(Start, End, Leader, scale.ToModel(ArrowLength), scale.ToModel(LeaderArrowLength), scale.ToModel(TextGap), scale.ToModel(ExtensionOffset),
            scale.ToModel(ExtensionOverrun), scale.ToModel(FirstOffset), scale.ToModel(BaselineSpacing), scale.ToModel(LeaderLanding));

    public UnitsNet.Length TierOffset(UnitsNet.Length firstOffset, int tier)
        => firstOffset < UnitsNet.Length.Zero ? firstOffset - BaselineSpacing * tier : firstOffset + BaselineSpacing * tier;
}
