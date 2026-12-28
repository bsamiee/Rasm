using Rasm.Drafting.Linework;
using Rasm.Drafting.Scales;
using UnitsNet;

namespace Rasm.Drafting.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Poche(Option<HatchFill> Fill, StrokeStyle Outline, UnitsNet.Length Clearance) {
    public static Clause Source { get; } = Publication.Iso128Part50.At("5 to 10");

    public static Poche Of(SectionMaterial material, UnitsNet.Length thickness, DrawingScale scale, LineGroup lines) {
        LineWidth pen = lines.Stroke(LineRole.Hatching).Width;
        Option<HatchFill> fill = material.At(scale, pen);
        return scale.ToPaper(thickness) < pen.MinimumGap * 2
            ? new(HatchFill.Tinted.Solid, lines.Stroke(LineRole.Hatching), UnitsNet.Length.FromMillimeters(0.7m))
            : new(fill, lines.Stroke(fill.IsSome ? LineRole.HatchedCut : LineRole.Cut), UnitsNet.Length.Zero);
    }
}
