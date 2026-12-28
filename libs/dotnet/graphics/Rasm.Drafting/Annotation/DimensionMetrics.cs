using Rasm.Drafting.Linework;
using Rasm.Drafting.Scales;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextOrientation {
    Aligned,
    Unidirectional,
}

public sealed record DimensionRule {
    private DimensionRule(
        Terminator terminator, TextOrientation textOrientation, QuantityValue extensionLineWidths,
        Option<UnitsNet.Length> firstOffset = default, Option<UnitsNet.Length> spacing = default)
        => (Terminator, TextOrientation, ExtensionLineWidths, FirstOffset, Spacing) = (terminator, textOrientation, extensionLineWidths, firstOffset, spacing);

    public Terminator Terminator { get; }
    public TextOrientation TextOrientation { get; }
    public QuantityValue ExtensionLineWidths { get; }
    public Option<UnitsNet.Length> FirstOffset { get; }
    public Option<UnitsNet.Length> Spacing { get; }
    public Option<Clause> Source { get; private init; }

    public static readonly DimensionRule Iso129 = new(Terminator.ClosedArrow, TextOrientation.Aligned, 8) { Source = Publication.Iso129.At("5.4") };
    public static readonly DimensionRule AsmeY14 = new(
        Terminator.SlenderArrow, TextOrientation.Unidirectional, 8, UnitsNet.Length.FromMillimeters(10), UnitsNet.Length.FromMillimeters(6)) {
        Source = Publication.AsmeY14Part5.At("1.7.1.2"),
    };
    public static readonly DimensionRule Ncs = new(
        Terminator.Oblique, TextOrientation.Aligned, 8,
        UnitsNet.Length.FromInches(QuantityValue.FromTerms(9, 16)), UnitsNet.Length.FromInches(QuantityValue.FromTerms(3, 8))) {
        Source = Publication.Ncs.At("UDS 4.2, Dimensions"),
    };

    [MethodShape]
    public static Fin<DimensionRule> Validated(
        Terminator terminator, TextOrientation textOrientation, QuantityValue extensionLineWidths,
        Option<UnitsNet.Length> firstOffset = default, Option<UnitsNet.Length> spacing = default)
        => (Fault.Unless(Enum.IsDefined(textOrientation), DraftingReason.Range, textOrientation),
            Fault.Unless(QuantityValue.IsFinite(extensionLineWidths) && extensionLineWidths >= QuantityValue.Zero, DraftingReason.Range, extensionLineWidths),
            Fault.Unless(firstOffset.ForAll(SheetBounds.Measured) && spacing.ForAll(SheetBounds.Measured), DraftingReason.Range, (firstOffset, spacing)))
            .Apply((_, _, _) => new DimensionRule(terminator, textOrientation, extensionLineWidths, firstOffset, spacing)).As();
}

public sealed record DimensionMetrics {
    private DimensionMetrics(
        Terminator start, Terminator end, Terminator leader, UnitsNet.Length arrowLength, UnitsNet.Length leaderArrowLength, UnitsNet.Length textGap,
        UnitsNet.Length extensionOffset, UnitsNet.Length extensionOverrun, UnitsNet.Length firstOffset, UnitsNet.Length baselineSpacing, UnitsNet.Length leaderLanding)
        => (Start, End, Leader, ArrowLength, LeaderArrowLength, TextGap, ExtensionOffset, ExtensionOverrun, FirstOffset, BaselineSpacing, LeaderLanding) =
            (start, end, leader, arrowLength, leaderArrowLength, textGap, extensionOffset, extensionOverrun, firstOffset, baselineSpacing, leaderLanding);

    public Terminator Start { get; }
    public Terminator End { get; }
    public Terminator Leader { get; }
    public UnitsNet.Length ArrowLength { get; }
    public UnitsNet.Length LeaderArrowLength { get; }
    public UnitsNet.Length TextGap { get; }
    public UnitsNet.Length ExtensionOffset { get; }
    public UnitsNet.Length ExtensionOverrun { get; }
    public UnitsNet.Length FirstOffset { get; }
    public UnitsNet.Length BaselineSpacing { get; }
    public UnitsNet.Length LeaderLanding { get; }

    internal static DimensionMetrics From(DimensionRule rule, LineWidth line, UnitsNet.Length height, UnitsNet.Length stroke, UnitsNet.Length lineSpacing) {
        UnitsNet.Length arrow = rule.Terminator.Length(height);
        UnitsNet.Length extension = line.Width * rule.ExtensionLineWidths;
        UnitsNet.Length spacing = UnitMath.Max(rule.Spacing.IfNone(UnitsNet.Length.Zero), lineSpacing * 2);
        return new(rule.Terminator, rule.Terminator, rule.Terminator, arrow, arrow, stroke * 2, extension, extension, rule.FirstOffset.IfNone(spacing), spacing, stroke * 20);
    }

    [MethodShape]
    public static Fin<DimensionMetrics> Validated(
        Terminator start, Terminator end, Terminator leader, UnitsNet.Length arrowLength, UnitsNet.Length leaderArrowLength, UnitsNet.Length textGap,
        UnitsNet.Length extensionOffset, UnitsNet.Length extensionOverrun, UnitsNet.Length firstOffset, UnitsNet.Length baselineSpacing, UnitsNet.Length leaderLanding)
        => Seq(arrowLength, leaderArrowLength, textGap, extensionOffset, extensionOverrun, firstOffset, baselineSpacing, leaderLanding)
            .Map(static (length, index) => Fault.Unless(SheetBounds.Measured(length), DraftingReason.Range, length, index)).Traverse(static held => held).As()
            .Map(_ => new DimensionMetrics(
                start, end, leader, arrowLength, leaderArrowLength, textGap, extensionOffset, extensionOverrun, firstOffset, baselineSpacing, leaderLanding));

    public DimensionMetrics Scaled(DrawingScale scale)
        => new(Start, End, Leader, scale.ToModel(ArrowLength), scale.ToModel(LeaderArrowLength), scale.ToModel(TextGap), scale.ToModel(ExtensionOffset),
            scale.ToModel(ExtensionOverrun), scale.ToModel(FirstOffset), scale.ToModel(BaselineSpacing), scale.ToModel(LeaderLanding));

    public UnitsNet.Length TierOffset(UnitsNet.Length firstOffset, int tier)
        => firstOffset < UnitsNet.Length.Zero ? firstOffset - BaselineSpacing * tier : firstOffset + BaselineSpacing * tier;
}

public sealed record DimensionPlacement(bool ArrowsOutside, bool TextOutside, Angle TextAngle, UnitsNet.Length TextOffset, UnitsNet.Length TailExtension);
