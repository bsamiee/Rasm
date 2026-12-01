using System.Collections.Generic;
using Rasm.Rhino.Document.Units;
using Rhino.UI;
using SuperLinq;
using UnitsNet;
using UnitsNet.Units;
using DocObjects = Rhino.DocObjects;

namespace Rasm.Rhino.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Graduations {

    // --- [LADDERS]

    private static readonly Seq<(int Mantissa, int Divisions)> Mantissas = [(1, 10), (2, 4), (5, 5)];

    private static Seq<(QuantityValue Count, int Divisions)> Decades(QuantityValue least) =>
        toSeq(SuperEnumerable.Sequence((int)Math.Floor(Math.Log10(least.ToDouble())), (int)Math.Floor(Math.Log10(double.MaxValue)))
            .SelectMany(static power => Mantissas.Map(row => (Count: QuantityValue.FromPowerOfTen(row.Mantissa, power), row.Divisions)))
            .SkipWhile(row => row.Count < least)
            .Select(row => Divided(row, least)));

    private static (QuantityValue Count, int Divisions) Divided((QuantityValue Count, int Divisions) row, QuantityValue least) =>
        (row.Count, Enumerable.Range(1, row.Divisions).Last(count => row.Divisions % count is 0 && row.Count / count >= least));

    private static Seq<Graduation> Spanned(IEnumerable<(QuantityValue Count, int Divisions)> rows, Func<QuantityValue, double> value, ValueFormat format, double span) =>
        toSeq(rows.Select(row => new Graduation(value(row.Count), row.Divisions, format)).TakeWhile(static row => double.IsFinite(row.Step)).TakeUntil(row => row.Step >= span)).Strict();

    private static (double Radix, string Separator, int Padding) Piece(double radix, string separator) => (radix, separator, (int)Math.Ceiling(Math.Log10(radix)));

    // --- [NUMBERS]

    public static Seq<Graduation> Number(int decimals, double span, ValueFormat format) =>
        Spanned(Decades(QuantityValue.FromPowerOfTen(1, -decimals)), static count => count.ToDouble(), format, span);

    public static Seq<Graduation> Stations(UnitsAndTolerances units, double span, double interval) =>
        Number(Quantities.Precision(fractional: false, units.Resolution, units.LengthUnit), span, new ValueFormat.Split(Piece(interval, "+")));

    // --- [LENGTHS]

    private static readonly ValueFormat Lengths = new ValueFormat.Length();

    private static readonly Seq<(QuantityValue Count, int Divisions)> Inches = [(1, 2), (3, 3), (6, 2)];

    public static Seq<Graduation> Linear(UnitsAndTolerances units, double span) =>
        units.Display switch {
            DistanceDisplayMode.Decimal => Number(units.Precision, span, Lengths),
            DistanceDisplayMode.Fractional or DistanceDisplayMode.FeetInches =>
                (Least: Quantities.Resolution(DistanceDisplayMode.Fractional, units.Precision, units.LengthUnit).Inches, Foot: Length.FromFeet(1).Inches) switch {
                    var (least, foot) => Spanned(
                        Enumerable.Range(1, units.Precision).Reverse()
                            .Select(halving => (Count: Quantities.Resolution(DistanceDisplayMode.Fractional, halving, units.LengthUnit).Inches, Divisions: 2))
                            .Concat(Inches)
                            .Append((foot, 12))
                            .Select(row => Divided(row, least))
                            .Concat(Decades(1).Skip(1).Select(row => (Count: row.Count * foot, row.Divisions))),
                        count => Quantities.As(Length.FromInches(count), units.LengthUnit),
                        Lengths,
                        span),
                },
        };

    // --- [ANGLES]

    private static readonly Angle Second = Angle.FromArcseconds(1);

    private static readonly Seq<(QuantityValue Count, int Divisions)> Degrees = [(1, 5), (2, 4), (5, 5), (10, 5), (15, 3), (30, 6), (45, 3), (90, 6), (180, 6), (360, 4)];

    private static readonly Seq<(QuantityValue Count, int Divisions)> Sexagesimal = [
        (Second.Degrees, 1), (Angle.FromArcseconds(5).Degrees, 5), (Angle.FromArcseconds(15).Degrees, 3), (Angle.FromArcseconds(30).Degrees, 6),
        (Angle.FromArcminutes(1).Degrees, 4), (Angle.FromArcminutes(5).Degrees, 5), (Angle.FromArcminutes(15).Degrees, 3), (Angle.FromArcminutes(30).Degrees, 6),
    ];

    private static readonly Seq<string> Points = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"];

    public static Seq<Graduation> Angular(DocObjects.DimensionStyle.AngleDisplayFormat display) =>
        (display switch {
            DocObjects.DimensionStyle.AngleDisplayFormat.DecimalDegrees => (Rows: Decades(Second.Degrees).TakeWhile(static row => row.Count < 1) + Degrees, Unit: AngleUnit.Degree),
            DocObjects.DimensionStyle.AngleDisplayFormat.DegMinSec => (Rows: Sexagesimal + Degrees, Unit: AngleUnit.Degree),
            DocObjects.DimensionStyle.AngleDisplayFormat.Radians => (Rows: Decades(Second.Radians), Unit: AngleUnit.Radian),
            DocObjects.DimensionStyle.AngleDisplayFormat.Grads => (Rows: Decades(Second.Gradians), Unit: AngleUnit.Gradian),
        }) switch {
            var (rows, unit) => Spanned(rows, count => Angle.From(count, unit).Radians.ToDouble(), new ValueFormat.Angle(display), Angle.FromRevolutions(1).Radians.ToDouble()),
        };

    public static Seq<Graduation> Compass(DocObjects.DimensionStyle.AngleDisplayFormat display) =>
        Angle.FromRevolutions(QuantityValue.FromTerms(1, Points.Count)).Radians.ToDouble() switch {
            var point => Angular(display).Filter(row => row.Step < point).Add(new Graduation(point, 3, new ValueFormat.Item(Points))),
        };

    // --- [TIME]

    private static readonly Seq<(Duration Step, int Divisions)> Clock = [
        (Duration.FromSeconds(1), 4), (Duration.FromSeconds(5), 5), (Duration.FromSeconds(10), 5), (Duration.FromSeconds(15), 3), (Duration.FromSeconds(30), 6),
        (Duration.FromMinutes(1), 6), (Duration.FromMinutes(5), 5), (Duration.FromMinutes(10), 5), (Duration.FromMinutes(15), 3), (Duration.FromMinutes(30), 6),
        (Duration.FromHours(1), 4),
    ];

    public static Seq<Graduation> Time() =>
        new ValueFormat.Split(Piece(Duration.FromMinutes(1).TotalSeconds, ":"), Piece(Duration.FromHours(1).TotalMinutes, ":")) switch {
            var clock => Clock.Map(row => new Graduation(row.Step.TotalSeconds, row.Divisions, clock)),
        };
}
