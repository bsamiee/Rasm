using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Units;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.Documents.Units;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoQuantities {
    public static QuantityFormat Of(RhinoDoc doc, Option<Space> space = default, bool coordinates = false)
        => Of(() => DocumentUnits.Read(doc, space).RunSafe(), coordinates);

    public static QuantityFormat Of(DocumentUnits units, bool coordinates = false) => Of(() => units, coordinates);

    private static QuantityFormat Of(Func<Fin<DocumentUnits>> read, bool coordinates)
        => new(LocalText.Culture) {
            Written = (notation, value) => notation switch {
                Notation.Spatial { Power: >= 1 and <= 3 } spatial when RhinoMath.IsValidDouble(value) =>
                    read().ToOption().Bind(units => Written(units, spatial, coordinates ? value : notation.Shown(value, units.Length))),
                Notation.Spatial or Notation.Number or Notation.Angle or Notation.Time or Notation.Physical => None,
            },
            Parsed = (notation, text) => notation switch {
                Notation.Spatial { Power: >= 1 and <= 3 } spatial =>
                    Some(read().Bind(units => Entered(units, spatial, text).RunSafe()
                        .Map(value => coordinates ? value : notation.Based(value, units.Length)))),
                Notation.Angle => Some((UnitText.ParseNumber(text).Map(number => notation.Based(number, LengthUnit.None))
                    | @catch(_ => UnitText.ParseAngle(text).Map(static angle => angle.Radians.ToDouble()))).RunSafe()),
                Notation.Number => Some(UnitText.ParseNumber(text).RunSafe()),
                Notation.Spatial or Notation.Time or Notation.Physical => None,
            },
        };

    private static Option<(string Figure, Option<string> Unit)> Written(DocumentUnits units, Notation.Spatial notation, double amount)
        => Conversions.Present(amount).Bind(value => notation.Power is 1
            ? Conversions.Present(units.Figure(value, appendUnit: true, notation.Places.Map(places =>
                Resolution.Of(DistanceDisplayMode.Decimal, places, units.Length).Precision(units.Display, units.Length)))).Map(static figure => (figure, Option<string>.None))
            : Conversions.Present(Localization.FormatNumber(value, LengthUnit.None, DistanceDisplayMode.Decimal, notation.Places.IfNone(units.Precision), appendUnitSystemName: false))
                .Map(figure => (figure, notation.Symbol(units.Length))));

    private static IO<double> Entered(DocumentUnits units, Notation.Spatial notation, string text)
        => notation.Power is 1
            ? UnitText.ParseLength(text, units.Length).Map(length => Quantities.As(length, units.Length))
            : UnitText.ParseNumber(notation.Symbol(units.Length)
                .Filter(symbol => text.EndsWith(symbol, StringComparison.OrdinalIgnoreCase))
                .Map(symbol => text[..^symbol.Length].TrimEnd()).IfNone(text));

    extension(Notation notation) {
        public double Shown(double based, LengthUnit length)
            => notation switch {
                Notation.Spatial { Power: var power } => based * double.Pow(LengthUnit.Scale(in LengthUnit.Meters, in length), power),
                Notation.Angle or Notation.Physical => notation.UnitInfo.Map(unit => unit.ConversionFromBase.Evaluate(based).ToDouble()).IfNone(based),
                Notation.Number or Notation.Time => based,
            };

        public double Based(double shown, LengthUnit length)
            => notation switch {
                Notation.Spatial { Power: var power } => shown * double.Pow(LengthUnit.Scale(in length, in LengthUnit.Meters), power),
                Notation.Angle or Notation.Physical => notation.UnitInfo.Map(unit => unit.ConversionToBase.Evaluate(shown).ToDouble()).IfNone(shown),
                Notation.Number or Notation.Time => shown,
            };

        public Option<string> Symbol(LengthUnit length)
            => notation switch {
                Notation.Spatial { Power: >= 1 and <= 3 and var power } when !LengthUnit.IsNone(in length) => Conversions.Present(length.DisplaySymbol).Map(symbol => power switch {
                    2 => $"{symbol}²",
                    3 => $"{symbol}³",
                    _ => symbol,
                }),
                Notation.Angle or Notation.Physical => notation.UnitInfo.Map(static unit => UnitsNet.UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(unit, LocalText.Culture)),
                Notation.Number { Suffix: var suffix } => Conversions.Present(suffix),
                Notation.Spatial or Notation.Time => None,
            };
    }
}
