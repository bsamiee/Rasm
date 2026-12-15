using Rasm.RhinoCommon.Documents.Units;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoQuantities {
    public static QuantityFormat Of(RhinoDoc doc, Option<Space> space = default)
        => new(LocalText.Culture) {
            Written = (dimension, value) => dimension switch {
                Dimension.Length { Power: var power } => Units(doc, space).Bind(units => Measured(doc, units, power, value)),
                Dimension.Number or Dimension.Angle or Dimension.Time or Dimension.Physical => None,
            },
            Parsed = (dimension, text) => dimension switch {
                Dimension.Length { Power: 1 } => Units(doc, space).Map(units => UnitText.Length(text, units.Length).Map(static length => length.Meters).RunSafe()),
                Dimension.Angle => Some(UnitText.Angle(text).Map(static angle => angle.Radians).RunSafe()),
                Dimension.Number => Some(UnitText.Number(text).RunSafe()),
                Dimension.Length or Dimension.Time or Dimension.Physical => None,
            },
        };

    private static Option<DocumentUnits> Units(RhinoDoc doc, Option<Space> space) => DocumentUnits.Read(doc, space).RunSafe().ToOption();

    private static Option<(string Figure, Option<string> Unit)> Measured(RhinoDoc doc, DocumentUnits units, int power, double meters)
        => (power, Scaled: meters * double.Pow(LengthUnit.Scale(LengthUnit.Meters, units.Length), power)) switch {
            (1, _) => Some((units.Format(UnitsNet.Length.FromMeters(meters), appendUnit: true), Option<string>.None)),
            (2, var area) => Some((Localization.FormatArea(area, units.Length.ToUnitSystem(out double _), doc.DimStyles.Current, alternate: false), Option<string>.None)),
            (3, var volume) => Some((Localization.FormatVolume(volume, units.Length.ToUnitSystem(out double _), doc.DimStyles.Current, alternate: false), Option<string>.None)),
            _ => None,
        };
}
