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
        => Parsed(text, Settled(settings), unit).Map(value => Quantities.From(value, unit));

    public static IO<double> Number(string text, Option<StringParserSettings> settings = default) => Parsed(text, Settled(settings), LengthUnit.None);

    private static StringParserSettings Settled(Option<StringParserSettings> settings) => settings.IfNone(static () => StringParserSettings.DefaultParseSettings);

    private static IO<double> Parsed(string text, StringParserSettings settings, LengthUnit unit)
        => Whole(text, settings).Bind(parsed => IO.lift(Read(parsed, unit, text))).Bracket();

    private static IO<LengthValue> Whole(string text, StringParserSettings settings)
        => from read in IO.lift(() => (Value: Optional(LengthValue.Create(text, settings, out bool whole)), Whole: whole))
           from owned in use(IO.lift(read.Value.ToFin(Fault.Of(RhinoReason.Unreadable, text))))
           from stated in IO.lift(Fault.Unless(read.Whole && !owned.IsUnset(), RhinoReason.Unreadable, text))
           select owned;

    private static Fin<double> Read(LengthValue parsed, LengthUnit unit, string text)
        => LengthUnit.IsNone(parsed.Units) || !LengthUnit.IsNone(in unit) ? parsed.Length(unit) : Fault.Of(RhinoReason.Unreadable, text);

    // --- [SCALES]

    public static IO<DrawingScale> Scale(string text, LengthUnit unit, Option<StringParserSettings> settings = default)
        => (from sides in IO.lift(() => text.Split([':', '='], StringSplitOptions.TrimEntries) is [var first, var second]
             ? Fin.Succ((Paper: first, Model: second))
             : Fault.Of(RhinoReason.Unreadable, text))
            from parsing in IO.lift(() => Settled(settings))
            from paper in Whole(sides.Paper, parsing)
            from model in Whole(sides.Model, parsing)
            from lengths in IO.lift((Read(paper, unit, text), Read(model, unit, text)).Apply(static (left, right) => (Paper: left, Model: right)).As())
            from positive in IO.lift(Fault.Unless(lengths.Paper > 0d && lengths.Model > 0d, RhinoReason.Unreadable, text))
            from parsed in IO.lift(DrawingScale.Validated(Quantities.From(lengths.Paper, unit) / Quantities.From(lengths.Model, unit)))
            select parsed).Bracket();

    // --- [ANGLES]

    public static IO<Angle> Angle(string text, Option<StringParserSettings> settings = default)
        => IO.lift(() => Settled(settings)).Bind(parsing => IO.lift(
            from stated in Turned(text, parsing, AngleUnitSystem.Radians)
            from written in Conversions.Known(stated.Written is AngleUnitSystem.None ? parsing.DefaultAngleUnitSystem : stated.Written)
            let unit = written switch {
                AngleUnitSystem.Turns => Revolution,
                AngleUnitSystem.Degrees => Degree,
                AngleUnitSystem.Minutes => Arcminute,
                AngleUnitSystem.Seconds => Arcsecond,
                AngleUnitSystem.Gradians => Gradian,
                AngleUnitSystem.None or AngleUnitSystem.Radians or AngleUnitSystem.Unset => Radian,
            }
            from read in unit is Radian ? stated : Turned(text, parsing, written)
            select new Angle(Quantities.Exact(read.Value), unit)));

    private static Fin<(double Value, AngleUnitSystem Written)> Turned(string text, StringParserSettings settings, AngleUnitSystem wanted) {
        StringParserSettings? results = null;
        AngleUnitSystem written = AngleUnitSystem.None;
        int count = StringParser.ParseAngleExpession(text, 0, -1, settings, wanted, out double value, ref results, ref written);
        return count is not 0 && count == text.Length ? (value, written) : Fault.Of(RhinoReason.Unreadable, text);
    }
}
