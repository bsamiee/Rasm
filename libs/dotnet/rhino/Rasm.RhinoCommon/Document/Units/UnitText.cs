using Rasm.Drafting;
using Rhino;
using Rhino.Input;
using UnitsNet;
using static UnitsNet.Units.AngleUnit;

namespace Rasm.RhinoCommon.Document.Units;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class UnitText {

    // --- [LENGTHS]

    public static IO<UnitsNet.Length> ParseLength(string text, StringParserSettings settings, LengthUnit spaceUnit)
        => Parsed(text, settings, spaceUnit).Map(value => Quantities.From(value, spaceUnit));

    public static IO<double> ParseNumber(string text, StringParserSettings settings)
        => Parsed(text, settings, LengthUnit.None);

    private static IO<double> Parsed(string text, StringParserSettings settings, LengthUnit spaceUnit)
        => Whole(text, settings).Bind(parsed => IO.lift(Read(parsed, spaceUnit, text))).Bracket();

    private static IO<LengthValue> Whole(string text, StringParserSettings settings)
        => from read in IO.lift(() => (Value: Optional(LengthValue.Create(text, settings, out bool whole)), Whole: whole))
           from owned in use(IO.lift(read.Value.ToFin(Fault.Of(RhinoReason.Unreadable, text))))
           from stated in IO.lift(Fault.Unless(read.Whole && !owned.IsUnset(), RhinoReason.Unreadable, text))
           select owned;

    private static Fin<double> Read(LengthValue parsed, LengthUnit spaceUnit, string text)
        => LengthUnit.IsNone(parsed.Units) || !LengthUnit.IsNone(in spaceUnit) ? parsed.Length(spaceUnit) : Fault.Of(RhinoReason.Unreadable, text);

    // --- [SCALES]

    public static IO<DrawingScale> ParseScale(string text, StringParserSettings settings, LengthUnit spaceUnit)
        => (from sides in IO.lift(() => text.Split([':', '='], StringSplitOptions.TrimEntries) is [var first, var second]
             ? Fin.Succ((Paper: first, Model: second))
             : Fault.Of(RhinoReason.Unreadable, text))
            from paper in Whole(sides.Paper, settings)
            from model in Whole(sides.Model, settings)
            from lengths in IO.lift((Read(paper, spaceUnit, text), Read(model, spaceUnit, text)).Apply(static (left, right) => (Paper: left, Model: right)).As())
            from positive in IO.lift(Fault.Unless(lengths.Paper > 0d && lengths.Model > 0d, RhinoReason.Unreadable, text))
            from parsed in IO.lift(DrawingScale.Validated(Quantities.From(lengths.Paper, spaceUnit) / Quantities.From(lengths.Model, spaceUnit)))
            select parsed).Bracket();

    // --- [ANGLES]

    public static IO<Angle> ParseAngle(string text, StringParserSettings settings)
        => IO.lift(() =>
            from stated in Turned(text, settings, AngleUnitSystem.Radians)
            let written = stated.Written is AngleUnitSystem.None ? settings.DefaultAngleUnitSystem : stated.Written
            let unit = written switch {
                AngleUnitSystem.Turns => Revolution,
                AngleUnitSystem.Degrees => Degree,
                AngleUnitSystem.Minutes => Arcminute,
                AngleUnitSystem.Seconds => Arcsecond,
                AngleUnitSystem.Gradians => Gradian,
                AngleUnitSystem.None or AngleUnitSystem.Radians or AngleUnitSystem.Unset => Radian,
            }
            from read in unit is Radian ? Fin.Succ(stated) : Turned(text, settings, written)
            select Angle.From(Quantities.Exact(read.Value), unit));

    private static Fin<(double Value, AngleUnitSystem Written)> Turned(string text, StringParserSettings settings, AngleUnitSystem wanted) {
        StringParserSettings? results = null;
        AngleUnitSystem written = AngleUnitSystem.None;
        int count = StringParser.ParseAngleExpession(text, 0, -1, settings, wanted, out double value, ref results, ref written);
        return count is not 0 && count == text.Length ? (value, written) : Fault.Of(RhinoReason.Unreadable, text);
    }
}
