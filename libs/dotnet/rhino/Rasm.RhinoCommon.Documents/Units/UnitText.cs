using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Input;
using UnitsNet;
using static UnitsNet.Units.AngleUnit;

namespace Rasm.RhinoCommon.Documents.Units;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class UnitText {

    // --- [LENGTHS]

    public static IO<UnitsNet.Length> Length(string text, LengthUnit unit, Option<StringParserSettings> settings = default)
        => IO.lift(() => Parsed(text, unit, settings.IfNone(static () => StringParserSettings.DefaultParseSettings)).Map(value => Quantities.From(value, unit)));

    public static IO<double> Number(string text, Option<StringParserSettings> settings = default)
        => IO.lift(() => Parsed(text, LengthUnit.None, settings.IfNone(static () => StringParserSettings.DefaultParseSettings)));

    private static Fin<double> Parsed(string text, LengthUnit unit, StringParserSettings settings) {
        using LengthValue? parsed = LengthValue.Create(text, settings, out bool whole);
        return whole && parsed is not null && !parsed.IsUnset() && (!LengthUnit.IsNone(in unit) || LengthUnit.IsNone(parsed.Units))
            && parsed.Length(unit) is var length && RhinoMath.IsValidDouble(length)
            ? length
            : Fault.Of(RhinoReason.Unreadable, text);
    }

    // --- [SCALES]

    public static IO<DrawingScale> Scale(string text, LengthUnit unit, Option<StringParserSettings> settings = default)
        => IO.lift(() => {
            StringParserSettings parsing = settings.IfNone(static () => StringParserSettings.DefaultParseSettings);
            return text.Split([':', '='], StringSplitOptions.TrimEntries) switch {
                [var first, var second] when first.Length > 0 && second.Length > 0 =>
                    from paper in Parsed(first, unit, parsing)
                    from model in Parsed(second, unit, parsing)
                    from positive in Fault.Unless(paper > 0d && model > 0d, RhinoReason.Unreadable, text)
                    from scale in DrawingScale.Validated(Quantities.Exact(paper) / Quantities.Exact(model))
                    select scale,
                _ => Fin.Fail<DrawingScale>(Fault.Of(RhinoReason.Unreadable, text)),
            };
        });

    // --- [ANGLES]

    public static IO<Angle> Angle(string text, Option<StringParserSettings> settings = default)
        => IO.lift(() => {
            StringParserSettings parsing = settings.IfNone(static () => StringParserSettings.DefaultParseSettings);
            StringParserSettings? results = null;
            AngleUnitSystem written = AngleUnitSystem.None;
            int count = StringParser.ParseAngleExpession(text, 0, -1, parsing, AngleUnitSystem.Radians, out double radians, ref results, ref written);
            return from whole in Fault.Unless(count > 0 && count == text.Length && RhinoMath.IsValidDouble(radians), RhinoReason.Unreadable, text)
                   from system in Conversions.Known(written is AngleUnitSystem.None ? parsing.DefaultAngleUnitSystem : written)
                   select UnitsNet.Angle.FromRadians(Quantities.Exact(radians)).ToUnit(system switch {
                       AngleUnitSystem.Turns => Revolution,
                       AngleUnitSystem.Degrees => Degree,
                       AngleUnitSystem.Minutes => Arcminute,
                       AngleUnitSystem.Seconds => Arcsecond,
                       AngleUnitSystem.Gradians => Gradian,
                       AngleUnitSystem.None or AngleUnitSystem.Radians or AngleUnitSystem.Unset => Radian,
                   });
        });
}
