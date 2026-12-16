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
        using LengthValue? parsed = LengthValue.Create(text, settings, out bool whole);
        return whole ? Measured(parsed, unit, text) : Fault.Of(RhinoReason.Unreadable, text);
    }

    private static Fin<double> Measured(LengthValue? parsed, LengthUnit unit, string text)
        => parsed?.IsUnset() is false && (!LengthUnit.IsNone(in unit) || LengthUnit.IsNone(parsed.Units))
            && parsed.Length(unit) is var length && RhinoMath.IsValidDouble(length)
            ? length
            : Fault.Of(RhinoReason.Unreadable, text);

    // --- [SCALES]

    public static IO<DrawingScale> ParseScale(string text, LengthUnit unit, Option<StringParserSettings> settings = default)
        => IO.lift(() => {
            using ScaleValue? parsed = text.AsSpan().ContainsAny(':', '=') && !text.Contains('\0', StringComparison.Ordinal)
                ? ScaleValue.Create(text, Settings(settings))
                : null;
            ScaleValue? scale = parsed?.IsUnset() is false ? parsed : null;
            using LengthValue? left = scale?.LeftLengthValue();
            using LengthValue? right = scale?.RightLengthValue();
            return from paper in Measured(left, unit, text)
                   from model in Measured(right, unit, text)
                   from positive in Fault.Unless(paper > 0d && model > 0d, RhinoReason.Unreadable, text)
                   from ratio in DrawingScale.Validated(Quantities.Exact(paper) / Quantities.Exact(model))
                   select ratio;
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
