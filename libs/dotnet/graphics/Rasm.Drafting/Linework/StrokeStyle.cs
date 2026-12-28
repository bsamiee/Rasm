using Rasm.Drafting.Scales;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Linework;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StrokeStyle(LineType Type, LineWidth Width, LineCap Cap) {
    private static readonly Ratio s_full = Ratio.FromPercent(100);

    public Ratio Screening { get; init => field = UnitMath.Clamp(value, Ratio.Zero, s_full); } = s_full;
    public Ratio Transparency { get; init => field = UnitMath.Clamp(value, Ratio.Zero, s_full); } = Ratio.Zero;

    public bool IsContinuous => Type.IsContinuous;
    public IterableNE<UnitsNet.Length> Pattern => Type.Pattern(Width, Cap);
    public UnitsNet.Length Period => Type.Period(Width, Cap);

    public IterableNE<UnitsNet.Length> PatternAt(DrawingScale scale) => Pattern.Map(scale.ToModel);

    public Option<QuantityValue> FitScale(UnitsNet.Length span, int minimumCycles = 1)
        => !IsContinuous && minimumCycles >= 0 && SheetBounds.Positive(span)
            ? Some(Period).Filter(SheetBounds.Positive).Map(period => {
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
