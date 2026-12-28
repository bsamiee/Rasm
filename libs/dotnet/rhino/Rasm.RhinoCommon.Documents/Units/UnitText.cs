using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Input;
using UnitsNet;
using static UnitsNet.Units.AngleUnit;

namespace Rasm.RhinoCommon.Documents.Units;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class UnitText {

    // --- [LENGTHS]

    public static IO<UnitsNet.Length> ParseLength(string text, LengthUnit unit, Option<StringParserSettings> settings = default)
        => IO.lift(() => from read in Parsed(text, unit, settings)
                         from measured in Fault.Unless(read.Unit.IsNone || !LengthUnit.IsNone(in unit), RhinoReason.Unreadable, text)
                         from length in Measured(read, unit)
                         select length);

    public static IO<double> ParseNumber(string text, Option<StringParserSettings> settings = default)
        => IO.lift(() => from read in Parsed(text, LengthUnit.None, settings)
                         from bare in Fault.Unless(read.Unit.IsNone, RhinoReason.Unreadable, text)
                         select read.Value);

    private static Fin<UnitsNet.Length> Measured((double Value, Option<LengthUnit> Unit) read, LengthUnit unit)
        => Quantities.TryExact(read.Value).Map(exact => Quantities.From(exact, read.Unit.IfNone(unit)));

    private static Fin<(double Value, Option<LengthUnit> Unit)> Parsed(string text, LengthUnit unit, Option<StringParserSettings> settings) {
        StringParserSettings parsing = settings.IfNone(static () => StringParserSettings.DefaultParseSettings);
        string plain = Plain(text.Trim());
        string written = parsing.ParseIntegerDashFraction ? MixedNumber.Replace(plain, Dashed) : plain;
        Option<string> suffix = LengthUnit.IsCustom(in unit)
            ? Seq(unit.DisplaySymbol, unit.Name).Find(name => name.Length > 0 && written.EndsWith(name, StringComparison.OrdinalIgnoreCase))
            : None;
        string amount = suffix.Map(name => written[..^name.Length].TrimEnd()).IfNone(written);
        Rhino.UnitSystem system = Rhino.UnitSystem.None;
        StringParserSettings? results = null;
        int count = StringParser.ParseLengthExpession(amount, 0, -1, parsing, Rhino.UnitSystem.None, out double value, ref results, ref system);
        return (count > 0 && count == amount.Length && RhinoMath.IsValidDouble(value), system) switch {
            (true, Rhino.UnitSystem.None) => (value, suffix.Map(_ => unit)),
            (true, _) when suffix.IsNone && LengthUnit.IsKnownLengthUnit(system, out LengthUnit stated) => (value, Some(stated)),
            _ => Fault.Of(RhinoReason.Unreadable, text),
        };

        static string Dashed(Match match)
            => BigInteger.TryParse(match.Groups["over"].ValueSpan, CultureInfo.InvariantCulture, out BigInteger over)
                && BigInteger.TryParse(match.Groups["under"].ValueSpan, CultureInfo.InvariantCulture, out BigInteger under) && over < under
                ? $"-{match.ValueSpan.TrimStart()}"
                : match.Value;
    }

    private static string Plain(string text)
        => string.Concat(text.Select(static mark => (mark, Digit: CharUnicodeInfo.GetDecimalDigitValue(mark)) switch {
            ('٫', _) => '.',
            (_, >= 0 and var digit) => (char)('0' + digit),
            _ => mark,
        }));

    [GeneratedRegex("(?<=[0-9])\\s+(?<over>[0-9]+)/(?<under>[0-9]+)", RegexOptions.CultureInvariant)]
    private static partial Regex MixedNumber { get; }

    // --- [SCALES]

    public static IO<DrawingScale> ParseScale(string text, LengthUnit unit, Option<StringParserSettings> settings = default)
        => IO.lift(() => text.Split(':', '=') is [var left, var right]
            ? from paper in Parsed(left, unit, settings)
              from model in Parsed(right, unit, settings)
              from positive in Fault.Unless(paper.Value > 0d && model.Value > 0d, RhinoReason.Unreadable, text)
              from comparable in Fault.Unless(paper.Unit.IsSome == model.Unit.IsSome || !LengthUnit.IsNone(in unit), RhinoReason.Unreadable, text)
              from drawn in Measured(paper, unit)
              from built in Measured(model, unit)
              from scale in DrawingScale.Between(drawn, built)
              select scale
            : Fault.Of(RhinoReason.Unreadable, text));

    // --- [ANGLES]

    public static IO<Angle> ParseAngle(string text, Option<StringParserSettings> settings = default)
        => IO.lift(() => {
            StringParserSettings parsing = settings.IfNone(static () => StringParserSettings.DefaultParseSettings);
            StringParserSettings? results = null;
            AngleUnitSystem written = AngleUnitSystem.None;
            int count = StringParser.ParseAngleExpession(Plain(text), 0, -1, parsing, AngleUnitSystem.Radians, out double radians, ref results, ref written);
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
        });
}
