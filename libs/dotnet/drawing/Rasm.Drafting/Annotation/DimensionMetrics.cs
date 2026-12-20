using Rasm.Drafting.Sheets;
using Rasm.Drafting.Scales;
using UnitsNet;

namespace Rasm.Drafting.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DimensionFit {
    Inside,
    ArrowsOutside,
    TextOutside,
    BothOutside,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DimensionMetrics(
    Terminator Start, Terminator End, Terminator Leader, UnitsNet.Length ArrowLength, UnitsNet.Length LeaderArrowLength, UnitsNet.Length TextGap,
    UnitsNet.Length ExtensionOffset, UnitsNet.Length ExtensionOverrun, UnitsNet.Length BaselineSpacing, UnitsNet.Length LeaderLanding) {
    internal static DimensionMetrics From(Terminator terminator, UnitsNet.Length height, UnitsNet.Length thickness, UnitsNet.Length characterSpacing, UnitsNet.Length lineSpacing) {
        UnitsNet.Length arrow = terminator.Length(height);
        return new(terminator, terminator, terminator, arrow, arrow, characterSpacing, thickness * 8, thickness * 8, lineSpacing * 2, thickness * 20);
    }

    internal bool Measured => DraftingConvention.Measured(ArrowLength) && DraftingConvention.Measured(LeaderArrowLength)
        && DraftingConvention.Measured(TextGap) && DraftingConvention.Measured(ExtensionOffset) && DraftingConvention.Measured(ExtensionOverrun)
        && DraftingConvention.Measured(BaselineSpacing) && DraftingConvention.Measured(LeaderLanding);

    public static Fin<DimensionMetrics> Validated(
        Terminator start, Terminator end, Terminator leader, UnitsNet.Length arrowLength, UnitsNet.Length leaderArrowLength, UnitsNet.Length textGap,
        UnitsNet.Length extensionOffset, UnitsNet.Length extensionOverrun, UnitsNet.Length baselineSpacing, UnitsNet.Length leaderLanding) {
        DimensionMetrics candidate = new(start, end, leader, arrowLength, leaderArrowLength, textGap, extensionOffset, extensionOverrun, baselineSpacing, leaderLanding);
        return candidate.Measured ? candidate : new DraftingReason.DimensionLengths(candidate);
    }

    public DimensionMetrics Scaled(DrawingScale scale)
        => new(Start, End, Leader, scale.ToModel(ArrowLength), scale.ToModel(LeaderArrowLength), scale.ToModel(TextGap),
            scale.ToModel(ExtensionOffset), scale.ToModel(ExtensionOverrun), scale.ToModel(BaselineSpacing), scale.ToModel(LeaderLanding));

    public UnitsNet.Length TierOffset(UnitsNet.Length firstOffset, int tier)
        => firstOffset < UnitsNet.Length.Zero ? firstOffset - BaselineSpacing * tier : firstOffset + BaselineSpacing * tier;
}

public sealed record DimensionPlacement(DimensionFit Fit, Angle TextAngle, UnitsNet.Length TextOffset, UnitsNet.Length TailExtension) {
    public bool ArrowsInverted => Fit is DimensionFit.ArrowsOutside or DimensionFit.BothOutside;
}
