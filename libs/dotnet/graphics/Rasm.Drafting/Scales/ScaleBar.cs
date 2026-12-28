using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using System.Globalization;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Drafting.Scales;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ScaleBar {
    private ScaleBar(DrawingScale scale, UnitsNet.Length division, int count) => (Scale, Division, Count) = (scale, division, count);

    public DrawingScale Scale { get; }
    public UnitsNet.Length Division { get; }
    public int Count { get; }
    public UnitsNet.Length PaperLength => Scale.ToPaper(Division) * Count;

    public static Clause Source { get; } = Publication.Ncs.At("UDS 4.2, Scale");

    [MethodShape]
    public static Fin<ScaleBar> Validated(DrawingScale scale, UnitsNet.Length division, int count)
        => (Fault.Unless(SheetBounds.Positive(division), DraftingReason.Range, division), Fault.Unless(count >= 1, DraftingReason.Range, count))
            .Apply((_, _) => new ScaleBar(scale, division, count)).As();

    public static Fin<ScaleBar> Fitting(DrawingScale scale, UnitsNet.Length paperLength, LengthUnit unit, int divisions = 5)
        => (Fault.Unless(SheetBounds.Positive(paperLength), DraftingReason.Range, paperLength), Fault.Unless(divisions >= 1, DraftingReason.Range, divisions))
            .Apply((_, _) => scale.ToModel(paperLength).ToUnit(unit)).As()
            .Bind(model => {
                QuantityValue widest = model.Value / divisions;
                int power = (int)double.Floor(double.Log10(widest.ToDouble()));
                return Validated(scale, UnitsNet.Length.From(Seq(5, 2, 1).Map(step => QuantityValue.FromPowerOfTen(step, power)).Find(step => step <= widest)
                    .IfNone(QuantityValue.FromPowerOfTen(1, power)), unit), divisions);
            });

    public SheetMarks Marks(StyleMetrics style) {
        UnitsNet.Length step = Scale.ToPaper(Division);
        UnitsNet.Length height = style.Height / 2;
        LineWidth line = style.Lines.Stroke(LineRole.Dimension).Width;
        return new(
            [(line, new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, PaperLength, height).Outline)],
            toSeq(Enumerable.Range(0, Count + 1)).Map(at => (
                string.Create(CultureInfo.InvariantCulture, $"{(Division * at).Value}") + (at == Count ? $" {UnitsNet.Length.GetAbbreviation(Division.Unit, CultureInfo.InvariantCulture)}" : ""),
                (step * at, height + style.Height), style.Height, LabelAnchor.Center)),
            toSeq(Enumerable.Range(0, Count)).Filter(int.IsEvenInteger)
                .Map<(HatchFill, SheetBounds)>(at => (HatchFill.Tinted.Solid, new SheetBounds(step * at, UnitsNet.Length.Zero, step * (at + 1), height))));
    }
}
