using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using UnitsNet;

namespace Rasm.Drafting.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialLegend {
    private MaterialLegend(Seq<(SectionMaterial Material, Option<HatchFill> Fill, SheetBounds Swatch)> rows, LineGroup lines, UnitsNet.Length textHeight)
        => (Rows, Lines, TextHeight) = (rows, lines, textHeight);

    public Seq<(SectionMaterial Material, Option<HatchFill> Fill, SheetBounds Swatch)> Rows { get; }
    public LineGroup Lines { get; }
    public UnitsNet.Length TextHeight { get; }

    public static Clause Source { get; } = Publication.Iso128Part50.At("10");

    public static MaterialLegend Of(Seq<SectionMaterial> used, StyleMetrics style) {
        LineWidth pen = style.Lines.Stroke(LineRole.Hatching).Width;
        UnitsNet.Length height = style.BaselineSpacing * 2;
        UnitsNet.Length pitch = height + style.BaselineSpacing;
        return new(
            used.Distinct().Map((material, index) => (
                material,
                material.At(style.Scale, pen) || material.Fills.Last.Map(row => row.Fill.At(style.Scale, pen)),
                new SheetBounds(UnitsNet.Length.Zero, pitch * -index - height, height * 2, pitch * -index))).Strict(),
            style.Lines, style.Height);
    }

    public SheetMarks Marks
        => new(
            Rows.Map(row => (Lines.Stroke(row.Fill.IsSome ? LineRole.HatchedCut : LineRole.Cut).Width, row.Swatch.Outline)),
            Rows.Map(row => (row.Material.Name, (row.Swatch.Right + TextHeight, row.Swatch.Center.Y), TextHeight, LabelAnchor.Left)),
            Rows.Choose(static row => row.Fill.Map(fill => (fill, row.Swatch))));
}
