using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoQuantities {
    public static QuantityFormat Of(RhinoDoc doc, Option<Space> space = default)
        => new(LocalText.Culture) {
            Written = (dimension, value) => dimension switch {
                Rasm.UI.Editing.Quantities.Dimension.Spatial { Power: >= 1 and <= 3 and var power } when RhinoMath.IsValidDouble(value) =>
                    DocumentUnits.Read(doc, space).Map(units => power == 1
                        ? Conversions.Present(units.Format(UnitsNet.Length.FromMeters(value), appendUnit: true))
                        : Formatted(doc, units.Length, power, value)).OnMainThread.RunSafe().ToOption().Flatten()
                        .Map(static figure => (figure, Option<string>.None)),
                Rasm.UI.Editing.Quantities.Dimension.Spatial or Rasm.UI.Editing.Quantities.Dimension.Number or Rasm.UI.Editing.Quantities.Dimension.Angle or Rasm.UI.Editing.Quantities.Dimension.Time or Rasm.UI.Editing.Quantities.Dimension.Physical => None,
            },
            Parsed = (dimension, text) => dimension switch {
                Rasm.UI.Editing.Quantities.Dimension.Spatial { Power: 1 } => Some(DocumentUnits.Read(doc, space)
                    .Bind(units => UnitText.ParseLength(text, units.Length)).Map(static length => length.Meters.ToDouble()).RunSafe()),
                Rasm.UI.Editing.Quantities.Dimension.Angle => Some(UnitText.ParseAngle(text).Map(static angle => angle.Radians.ToDouble()).RunSafe()),
                Rasm.UI.Editing.Quantities.Dimension.Number => Some(UnitText.ParseNumber(text).RunSafe()),
                Rasm.UI.Editing.Quantities.Dimension.Spatial or Rasm.UI.Editing.Quantities.Dimension.Time or Rasm.UI.Editing.Quantities.Dimension.Physical => None,
            },
        };

    private static Option<string> Formatted(RhinoDoc doc, LengthUnit unit, int power, double meters) {
        // Rhino's area and volume formatters take no scale for custom length units
        LengthUnit length = LengthUnit.IsCustom(in unit) ? LengthUnit.Meters : unit;
        double value = meters * double.Pow(LengthUnit.Scale(in LengthUnit.Meters, in length), power);
        return Conversions.Present(value).Bind(amount => {
            using DimensionStyle style = doc.DimStyles.Current;
            UnitSystem system = length.ToUnitSystem(out _);
            return Conversions.Present(power == 2
                ? Localization.FormatArea(amount, system, style, alternate: false)
                : Localization.FormatVolume(amount, system, style, alternate: false));
        });
    }
}
