using System.Collections.Generic;
using Rasm.RhinoCommon.Document.Units;
using Rhino.UI;
using SuperLinq;
using UnitsNet;
using UnitsNet.Units;
using static Rhino.DocObjects.DimensionStyle;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Graduation(double Step, int Divisions, ValueFormat Format) {

    // --- [MARKS]

    public Seq<Scalar> Marks { get; init; }

    // --- [SERIES]

    private static readonly Seq<(int Mantissa, int Divisions)> s_mantissas = [(1, 10), (2, 4), (5, 5)];

    private static Seq<(QuantityValue Count, int Divisions)> Decades(QuantityValue least)
        => toSeq(SuperEnumerable.Sequence((int)Math.Floor(Math.Log10(least.ToDouble())), (int)Math.Floor(Math.Log10(double.MaxValue)))
            .SelectMany(static power => s_mantissas.Map(row => (Count: QuantityValue.FromPowerOfTen(row.Mantissa, power), row.Divisions)))
            .SkipWhile(row => row.Count < least)
            .Select(row => Divided(row, least)));

    private static (QuantityValue Count, int Divisions) Divided((QuantityValue Count, int Divisions) row, QuantityValue least)
        => (row.Count, Enumerable.Range(1, row.Divisions).Last(count => row.Divisions % count is 0 && row.Count / count >= least));

    private static Seq<Graduation> Spanned(IEnumerable<(QuantityValue Count, int Divisions)> rows, Func<QuantityValue, double> value, ValueFormat format, double span)
        => toSeq(rows.Select(row => new Graduation(value(row.Count), row.Divisions, format)).TakeWhile(static row => double.IsFinite(row.Step)).TakeUntil(row => row.Step >= span)).Strict();

    private static (double Radix, string Separator, int Padding) Piece(double radix, string separator) => (radix, separator, int.Max(0, int.CreateSaturating(Math.Ceiling(Math.Log10(radix)))));

    // --- [NUMBERS]

    public static Seq<Graduation> Number(int decimals, double span, ValueFormat format)
        => Spanned(Decades(QuantityValue.FromPowerOfTen(1, -decimals)), static count => count.ToDouble(), format, span);

    public static Seq<Graduation> Stations(UnitsAndTolerances units, double span, double interval)
        => Number(units.Resolution.Precision(DistanceDisplayMode.Decimal, units.LengthUnit), span, new ValueFormat.Split(Piece(interval, "+")));

    // --- [LENGTHS]

    private static readonly ValueFormat s_lengths = new ValueFormat.Length();

    private static readonly QuantityValue s_foot = UnitsNet.Length.FromFeet(1).Inches;

    private static readonly Seq<(QuantityValue Count, int Divisions)> s_inches = [(1, 2), (3, 3), (6, 2), (s_foot, 12)];

    public static Seq<Graduation> Linear(UnitsAndTolerances units, double span)
        => units.Display switch {
            DistanceDisplayMode.Decimal => Number(units.Precision, span, s_lengths),
            DistanceDisplayMode.Fractional or DistanceDisplayMode.FeetInches => Spanned(
                Enumerable.Range(1, units.Precision).Reverse()
                    .Select(halving => (Count: Resolution.Of(DistanceDisplayMode.Fractional, halving, units.LengthUnit).Length.Inches, Divisions: 2))
                    .Concat(s_inches)
                    .Select(row => Divided(row, units.Resolution.Length.Inches))
                    .Concat(Decades(1).Skip(1).Select(static row => (Count: row.Count * s_foot, row.Divisions))),
                count => Quantities.As(UnitsNet.Length.FromInches(count), units.LengthUnit),
                s_lengths,
                span),
        };

    // --- [ANGLES]

    private static readonly Angle s_second = Angle.FromArcseconds(1);

    private static readonly Seq<(QuantityValue Count, int Divisions)> s_degrees = [(1, 5), (2, 4), (5, 5), (10, 5), (15, 3), (30, 6), (45, 3), (90, 6), (180, 6), (360, 4)];

    private static readonly Seq<(QuantityValue Count, int Divisions)> s_sexagesimal = [
        (s_second.Degrees, 1), (Angle.FromArcseconds(5).Degrees, 5), (Angle.FromArcseconds(15).Degrees, 3), (Angle.FromArcseconds(30).Degrees, 6),
        (Angle.FromArcminutes(1).Degrees, 4), (Angle.FromArcminutes(5).Degrees, 5), (Angle.FromArcminutes(15).Degrees, 3), (Angle.FromArcminutes(30).Degrees, 6),
    ];

    private static readonly Seq<string> s_points = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"];

    private static readonly double s_turn = Angle.FromRevolutions(1).Radians.ToDouble();

    private static readonly double s_point = s_turn / s_points.Count;

    private static readonly FrozenDictionary<AngleDisplayFormat, Seq<Graduation>> s_angular =
        Enum.GetValues<AngleDisplayFormat>().ToFrozenDictionary(static display => display, static display => display switch {
            AngleDisplayFormat.DecimalDegrees => Turned(Decades(s_second.Degrees).TakeWhile(static row => row.Count < 1) + s_degrees, AngleUnit.Degree, display),
            AngleDisplayFormat.DegMinSec => Turned(s_sexagesimal + s_degrees, AngleUnit.Degree, display),
            AngleDisplayFormat.Radians => Turned(Decades(s_second.Radians), AngleUnit.Radian, display),
            AngleDisplayFormat.Grads => Turned(Decades(s_second.Gradians), AngleUnit.Gradian, display),
        });

    private static readonly FrozenDictionary<AngleDisplayFormat, Seq<Graduation>> s_compass = s_angular.ToFrozenDictionary(
        static row => row.Key,
        static row => row.Value.Filter(static graduation => graduation.Step < s_point).Add(new Graduation(s_point, 3, new ValueFormat.Item(s_points))));

    private static Seq<Graduation> Turned(Seq<(QuantityValue Count, int Divisions)> rows, AngleUnit measured, AngleDisplayFormat display)
        => Spanned(rows, count => Angle.From(count, measured).Radians.ToDouble(), new ValueFormat.Angle(display), s_turn);

    public static Seq<Graduation> Angular(AngleDisplayFormat display) => s_angular[display];

    public static Seq<Graduation> Compass(AngleDisplayFormat display) => s_compass[display];

    // --- [TIME]

    private static readonly Seq<(NodaTime.Duration Step, int Divisions)> s_clock = [
        (NodaTime.Duration.FromSeconds(1), 4), (NodaTime.Duration.FromSeconds(5), 5), (NodaTime.Duration.FromSeconds(10), 5), (NodaTime.Duration.FromSeconds(15), 3), (NodaTime.Duration.FromSeconds(30), 6),
        (NodaTime.Duration.FromMinutes(1), 6), (NodaTime.Duration.FromMinutes(5), 5), (NodaTime.Duration.FromMinutes(10), 5), (NodaTime.Duration.FromMinutes(15), 3), (NodaTime.Duration.FromMinutes(30), 6),
        (NodaTime.Duration.FromHours(1), 4),
    ];

    private static readonly ValueFormat s_elapsed =
        new ValueFormat.Split(Piece(NodaTime.Duration.FromMinutes(1).TotalSeconds, ":"), Piece(NodaTime.Duration.FromHours(1).TotalMinutes, ":"));

    public static Seq<Graduation> Time { get; } = s_clock.Map(static row => new Graduation(row.Step.TotalSeconds, row.Divisions, s_elapsed)).Strict();
}
