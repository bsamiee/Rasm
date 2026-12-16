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
            Written = (notation, value) => notation switch {
                Notation.Spatial { Power: >= 1 and <= 3 and var power } when RhinoMath.IsValidDouble(value) =>
                    DocumentUnits.Read(doc, space).Map(units => Formatted(doc, units, power, value)).OnMainThread.RunSafe().ToOption().Flatten()
                        .Map(static figure => (figure, Option<string>.None)),
                Notation.Spatial or Notation.Number or Notation.Angle or Notation.Time or Notation.Physical => None,
            },
            Parsed = (notation, text) => notation switch {
                Notation.Spatial { Power: 1 } => Some(DocumentUnits.Read(doc, space)
                    .Bind(units => UnitText.ParseLength(text, units.Length)).Map(static length => length.Meters.ToDouble()).RunSafe()),
                Notation.Angle => Some(UnitText.ParseAngle(text).Map(static angle => angle.Radians.ToDouble()).RunSafe()),
                Notation.Number => Some(UnitText.ParseNumber(text).RunSafe()),
                Notation.Spatial or Notation.Time or Notation.Physical => None,
            },
        };

    private static Option<string> Formatted(RhinoDoc doc, DocumentUnits units, int power, double meters) {
        if (power is 1)
            return Conversions.Present(units.Format(UnitsNet.Length.FromMeters(meters), appendUnit: true));

        LengthUnit unit = units.Length;
        LengthUnit length = LengthUnit.IsCustom(in unit) ? LengthUnit.Meters : unit;
        double value = meters * double.Pow(LengthUnit.Scale(in LengthUnit.Meters, in length), power);
        return Conversions.Present(value).Bind(amount => {
            using DimensionStyle style = doc.DimStyles.Current;
            UnitSystem system = length.ToUnitSystem(out _);
            return Conversions.Present(power is 2
                ? Localization.FormatArea(amount, system, style, alternate: false)
                : Localization.FormatVolume(amount, system, style, alternate: false));
        });
    }
}
