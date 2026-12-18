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

    public static IO<UnitsNet.Length> ParseLength(string text, LengthUnit unit, Option<StringParserSettings> settings = default)
        => IO.lift(() => Parsed(text, unit, Settings(settings)).Map(value => Quantities.From(value, unit)));

    public static IO<double> ParseNumber(string text, Option<StringParserSettings> settings = default) => IO.lift(() => Parsed(text, LengthUnit.None, Settings(settings)));

    private static Fin<double> Parsed(string text, LengthUnit unit, StringParserSettings settings) {
        Rhino.UnitSystem written = Rhino.UnitSystem.None;
        StringParserSettings? results = null;
        int count = StringParser.ParseLengthExpession(text, 0, -1, settings, Rhino.UnitSystem.None, out double value, ref results, ref written);
        return (count > 0 && RhinoMath.IsValidDouble(value), written) switch {
            (true, Rhino.UnitSystem.None) when count == text.Length || UsesCustomUnit(text.AsSpan(count).Trim(), unit) => value,
            (true, _) when count == text.Length && !LengthUnit.IsNone(in unit) && LengthUnit.IsKnownLengthUnit(written, out LengthUnit source)
                && value * LengthUnit.Scale(in source, in unit) is var length && RhinoMath.IsValidDouble(length) => length,
            _ => Fault.Of(RhinoReason.Unreadable, text),
        };
    }

    private static bool UsesCustomUnit(ReadOnlySpan<char> suffix, LengthUnit unit)
        => LengthUnit.IsCustom(in unit) && (suffix.Equals(unit.DisplaySymbol, StringComparison.OrdinalIgnoreCase) || suffix.Equals(unit.Name, StringComparison.OrdinalIgnoreCase));

    // --- [SCALES]

    public static IO<DrawingScale> ParseScale(string text, LengthUnit unit, Option<StringParserSettings> settings = default)
        => IO.lift(() => text.Split([':', '='], StringSplitOptions.TrimEntries) switch {
            [{ Length: > 0 } left, { Length: > 0 } right] =>
                from paper in Parsed(left, unit, Settings(settings))
                from model in Parsed(right, unit, Settings(settings))
                from positive in Fault.Unless(paper > 0d && model > 0d, RhinoReason.Unreadable, text)
                from ratio in DrawingScale.Validated(Quantities.Exact(paper) / Quantities.Exact(model))
                select ratio,
            _ => Fault.Of(RhinoReason.Unreadable, text),
        });

    // --- [ANGLES]

    public static IO<Angle> ParseAngle(string text, Option<StringParserSettings> settings = default)
        => IO.lift(() => {
            StringParserSettings parsing = Settings(settings);
            StringParserSettings? results = null;
            AngleUnitSystem written = AngleUnitSystem.None;
            int count = StringParser.ParseAngleExpession(text, 0, -1, parsing, AngleUnitSystem.Radians, out double radians, ref results, ref written);
            return from whole in Fault.Unless(count > 0 && count == text.Length && RhinoMath.IsValidDouble(radians), RhinoReason.Unreadable, text)
                   from system in Conversions.Known(written is AngleUnitSystem.None ? parsing.DefaultAngleUnitSystem : written)
                   select Angle.FromRadians(Quantities.Exact(radians)).ToUnit(system switch {
                       AngleUnitSystem.Turns => Revolution,
                       AngleUnitSystem.Degrees => Degree,
                       AngleUnitSystem.Minutes => Arcminute,
                       AngleUnitSystem.Seconds => Arcsecond,
                       AngleUnitSystem.Gradians => Gradian,
                       AngleUnitSystem.None or AngleUnitSystem.Radians or AngleUnitSystem.Unset => Radian,
                   });
        });

    private static StringParserSettings Settings(Option<StringParserSettings> settings) => settings.IfNone(static () => StringParserSettings.DefaultParseSettings);
}
