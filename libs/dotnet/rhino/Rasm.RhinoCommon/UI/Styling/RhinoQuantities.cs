using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoQuantities {
    public static QuantityFormat Of(RhinoDoc doc, Option<Space> space = default, bool coordinates = false)
        => new(LocalText.Culture) {
            Written = (notation, value) => notation switch {
                Notation.Spatial { Power: >= 1 and <= 3 } spatial when RhinoMath.IsValidDouble(value) =>
                    DocumentUnits.Read(doc, space).Map(units => Written(units, spatial, coordinates ? value : notation.Shown(value, units.Length)))
                        .OnMainThread.RunSafe().ToOption().Flatten(),
                Notation.Spatial or Notation.Number or Notation.Angle or Notation.Time or Notation.Physical => None,
            },
            Parsed = (notation, text) => notation switch {
                Notation.Spatial { Power: >= 1 and <= 3 } spatial =>
                    Some(DocumentUnits.Read(doc, space).Bind(units => Entered(units, spatial, text)
                        .Map(value => coordinates ? value : notation.Based(value, units.Length))).OnMainThread.RunSafe()),
                Notation.Angle => Some((UnitText.ParseNumber(text).Map(number => notation.Based(number, LengthUnit.None))
                    | @catch(_ => UnitText.ParseAngle(text).Map(static angle => angle.Radians.ToDouble()))).RunSafe()),
                Notation.Number => Some(UnitText.ParseNumber(text).RunSafe()),
                Notation.Spatial or Notation.Time or Notation.Physical => None,
            },
        };

    private static Option<(string Figure, Option<string> Unit)> Written(DocumentUnits units, Notation.Spatial notation, double amount)
        => Conversions.Present(amount).Bind(value => notation.Power is 1
            ? Conversions.Present(units.Format(value, appendUnit: true, precision: notation.Places)).Map(static figure => (figure, Option<string>.None))
            : Conversions.Present(Localization.FormatNumber(value, LengthUnit.None, DistanceDisplayMode.Decimal, notation.Places.IfNone(units.Precision), appendUnitSystemName: false))
                .Map(figure => (figure, notation.Symbol(units.Length))));

    private static IO<double> Entered(DocumentUnits units, Notation.Spatial notation, string text)
        => notation.Power is 1
            ? UnitText.ParseLength(text, units.Length).Map(length => Quantities.As(length, units.Length))
            : UnitText.ParseNumber(notation.Symbol(units.Length)
                .Filter(symbol => text.EndsWith(symbol, StringComparison.CurrentCultureIgnoreCase))
                .Map(symbol => text[..^symbol.Length].TrimEnd()).IfNone(text));

    extension(Notation notation) {
        internal double Shown(double based, LengthUnit length)
            => notation switch {
                Notation.Spatial { Power: var power } => based * double.Pow(LengthUnit.Scale(in LengthUnit.Meters, in length), power),
                Notation.Angle { Unit: var unit } => Info(unit).ConversionFromBase.Evaluate(based).ToDouble(),
                Notation.Physical { Unit: var unit } => Info(unit).ConversionFromBase.Evaluate(based).ToDouble(),
                Notation.Number or Notation.Time => based,
            };

        internal double Based(double shown, LengthUnit length)
            => notation switch {
                Notation.Spatial { Power: var power } => shown * double.Pow(LengthUnit.Scale(in length, in LengthUnit.Meters), power),
                Notation.Angle { Unit: var unit } => Info(unit).ConversionToBase.Evaluate(shown).ToDouble(),
                Notation.Physical { Unit: var unit } => Info(unit).ConversionToBase.Evaluate(shown).ToDouble(),
                Notation.Number or Notation.Time => shown,
            };

        internal Option<string> Symbol(LengthUnit length)
            => notation switch {
                Notation.Spatial { Power: >= 1 and <= 3 and var power } when !LengthUnit.IsNone(in length) => Conversions.Present(length.DisplaySymbol).Map(symbol => power switch {
                    2 => string.Concat(symbol, "²"),
                    3 => string.Concat(symbol, "³"),
                    _ => symbol,
                }),
                Notation.Angle { Unit: var unit } => Some(UnitsNet.UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(Info(unit), LocalText.Culture)),
                Notation.Physical { Unit: var unit } => Some(UnitsNet.UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(Info(unit), LocalText.Culture)),
                Notation.Number { Suffix: var suffix } => Conversions.Present(suffix),
                Notation.Spatial or Notation.Time => None,
            };
    }

    private static UnitsNet.UnitInfo Info(UnitsNet.UnitKey unit) => UnitsNet.UnitsNetSetup.Default.Quantities.GetUnitInfo(unit);
}
