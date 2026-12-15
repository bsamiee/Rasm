using Rasm.RhinoCommon.Documents.Units;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoQuantities {
    public static QuantityFormat Of(RhinoDoc doc, Option<Space> space = default)
        => new(LocalText.Culture) {
            Written = (quantity, value) => quantity switch {
                Quantity.Length { Dimension: var dimension } => Units(doc, space).Bind(units => Measured(doc, units, dimension, value)),
                Quantity.Number or Quantity.Angle or Quantity.Time or Quantity.Unit => None,
            },
            Parsed = (quantity, text) => quantity switch {
                Quantity.Length { Dimension: 1 } => Units(doc, space).Map(units => UnitText.Length(text, units.Length).Map(static length => length.Meters).RunSafe()),
                Quantity.Angle => Some(UnitText.Angle(text).Map(static angle => angle.Radians).RunSafe()),
                Quantity.Number => Some(UnitText.Number(text).RunSafe()),
                Quantity.Length or Quantity.Time or Quantity.Unit => None,
            },
        };

    private static Option<DocumentUnits> Units(RhinoDoc doc, Option<Space> space) => DocumentUnits.Read(doc, space).RunSafe().ToOption();

    private static Option<(string Figure, Option<string> Unit)> Measured(RhinoDoc doc, DocumentUnits units, int dimension, double meters)
        => (dimension, Scale: LengthUnit.Scale(LengthUnit.Meters, units.Length), System: units.Length.ToUnitSystem(out double _)) switch {
            (1, _, _) => Some((units.Format(UnitsNet.Length.FromMeters(meters), appendUnit: true), Option<string>.None)),
            (2, var scale, var system) => Some((Localization.FormatArea(meters * scale * scale, system, doc.DimStyles.Current, alternate: false), Option<string>.None)),
            (3, var scale, var system) => Some((Localization.FormatVolume(meters * scale * scale * scale, system, doc.DimStyles.Current, alternate: false), Option<string>.None)),
            _ => None,
        };
}
