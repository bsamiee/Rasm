using System.Buffers;
using Rasm.Drafting.Scales;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Input;
using UnitsNet;
using static UnitsNet.Units.AngleUnit;

namespace Rasm.RhinoCommon.Documents.Units;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class UnitText {

    private static readonly SearchValues<char> s_scaleSeparators = SearchValues.Create([':', '=']);

    // --- [LENGTHS]

    public static IO<UnitsNet.Length> ParseLength(string text, LengthUnit unit, Option<StringParserSettings> settings = default)
        => IO.lift(() => WithSettings(settings, parsing => Parsed(text, unit, parsing))
            .Bind(value => Quantities.TryExact(value).Map(exact => Quantities.From(exact, unit))));

    public static IO<double> ParseNumber(string text, Option<StringParserSettings> settings = default)
        => IO.lift(() => WithSettings(settings, parsing => Parsed(text, LengthUnit.None, parsing)));

    private static Fin<double> Parsed(string text, LengthUnit unit, StringParserSettings settings) {
        Rhino.UnitSystem written = Rhino.UnitSystem.None;
        StringParserSettings? results = null;
        try {
            int count = StringParser.ParseLengthExpession(text, 0, -1, settings, Rhino.UnitSystem.None, out double value, ref results, ref written);
            return (count > 0 && RhinoMath.IsValidDouble(value), written) switch {
                (true, Rhino.UnitSystem.None) when count == text.Length || UsesCustomUnit(text.AsSpan(count).Trim(), unit) => value,
                (true, _) when count == text.Length && !LengthUnit.IsNone(in unit) && LengthUnit.IsKnownLengthUnit(written, out LengthUnit source)
                    && value * LengthUnit.Scale(in source, in unit) is var length && RhinoMath.IsValidDouble(length) => length,
                _ => Fault.Of(RhinoReason.Unreadable, text),
            };
        } finally {
            results?.Dispose();
        }
    }

    private static bool UsesCustomUnit(ReadOnlySpan<char> suffix, LengthUnit unit)
        => LengthUnit.IsCustom(in unit) && (suffix.Equals(unit.DisplaySymbol, StringComparison.OrdinalIgnoreCase) || suffix.Equals(unit.Name, StringComparison.OrdinalIgnoreCase));

    // --- [SCALES]

    public static IO<DrawingScale> ParseScale(string text, LengthUnit unit, Option<StringParserSettings> settings = default) {
        return IO.lift(() => SplitScale(text).ToFin(Fault.Of(RhinoReason.Unreadable, text)).Bind(Parse));

        Fin<DrawingScale> Parse((string Left, string Right) parts) => WithSettings(settings, parsing => Ratio(parts, parsing));

        Fin<DrawingScale> Ratio((string Left, string Right) parts, StringParserSettings parsing)
            => from paper in Parsed(parts.Left, unit, parsing)
               from model in Parsed(parts.Right, unit, parsing)
               from positive in Fault.Unless(paper > 0d && model > 0d, RhinoReason.Unreadable, text)
               from paperExact in Quantities.TryExact(paper)
               from modelExact in Quantities.TryExact(model)
               from ratio in DrawingScale.Validated(paperExact / modelExact)
               select ratio;
    }

    private static Option<(string Left, string Right)> SplitScale(string text) {
        ReadOnlySpan<char> span = text.AsSpan();
        int separator = span.IndexOfAny(s_scaleSeparators);
        ReadOnlySpan<char> left = separator > 0 ? span[..separator].Trim() : [];
        ReadOnlySpan<char> right = separator > 0 && separator < span.Length - 1 ? span[(separator + 1)..] : [];
        ReadOnlySpan<char> rightTrimmed = right.IndexOfAny(s_scaleSeparators) < 0 ? right.Trim() : [];
        return !left.IsEmpty && !rightTrimmed.IsEmpty ? Some((left.ToString(), rightTrimmed.ToString())) : None;
    }

    // --- [ANGLES]

    public static IO<Angle> ParseAngle(string text, Option<StringParserSettings> settings = default)
        => IO.lift(() => WithSettings(settings, parsing => {
            StringParserSettings? results = null;
            try {
                AngleUnitSystem written = AngleUnitSystem.None;
                int count = StringParser.ParseAngleExpession(text, 0, -1, parsing, AngleUnitSystem.Radians, out double radians, ref results, ref written);
                return from whole in Fault.Unless(count > 0 && count == text.Length && RhinoMath.IsValidDouble(radians), RhinoReason.Unreadable, text)
                       from exact in Quantities.TryExact(radians)
                       from system in Conversions.Known(written is AngleUnitSystem.None ? parsing.DefaultAngleUnitSystem : written)
                       select Angle.FromRadians(exact).ToUnit(system switch {
                           AngleUnitSystem.Turns => Revolution,
                           AngleUnitSystem.Degrees => Degree,
                           AngleUnitSystem.Minutes => Arcminute,
                           AngleUnitSystem.Seconds => Arcsecond,
                           AngleUnitSystem.Gradians => Gradian,
                           AngleUnitSystem.None or AngleUnitSystem.Radians or AngleUnitSystem.Unset => Radian,
                       });
            } finally {
                results?.Dispose();
            }
        }));

    private static Fin<T> WithSettings<T>(Option<StringParserSettings> settings, Func<StringParserSettings, Fin<T>> parse)
        => settings.Match(
            Some: parse,
            None: () => {
                using StringParserSettings defaults = StringParserSettings.DefaultParseSettings;
                return parse(defaults);
            });
}
