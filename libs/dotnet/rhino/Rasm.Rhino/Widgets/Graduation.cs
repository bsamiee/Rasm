using System.Collections.Generic;
using Rasm.Rhino.Document.Units;
using Rhino.UI;
using SuperLinq;
using UnitsNet;
using UnitsNet.Units;
using DocObjects = Rhino.DocObjects;

namespace Rasm.Rhino.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Graduation(double Step, int Divisions, ValueFormat Format) {

    // --- [MARKS]

    public Seq<Scalar> Marks { get; init; }

    // --- [SERIES]

    private static readonly Seq<(int Mantissa, int Divisions)> s_mantissas = [(1, 10), (2, 4), (5, 5)];

    private static Seq<(QuantityValue Count, int Divisions)> Decades(QuantityValue least) =>
        toSeq(SuperEnumerable.Sequence((int)Math.Floor(Math.Log10(least.ToDouble())), (int)Math.Floor(Math.Log10(double.MaxValue)))
            .SelectMany(static power => s_mantissas.Map(row => (Count: QuantityValue.FromPowerOfTen(row.Mantissa, power), row.Divisions)))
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

    private static readonly ValueFormat s_lengths = new ValueFormat.Length();

    private static readonly Seq<(QuantityValue Count, int Divisions)> s_inches = [(1, 2), (3, 3), (6, 2)];

    public static Seq<Graduation> Linear(UnitsAndTolerances units, double span) =>
        units.Display switch {
            DistanceDisplayMode.Decimal => Number(units.Precision, span, s_lengths),
            DistanceDisplayMode.Fractional or DistanceDisplayMode.FeetInches =>
                (Least: Quantities.Resolution(DistanceDisplayMode.Fractional, units.Precision, units.LengthUnit).Inches, Foot: Length.FromFeet(1).Inches) switch {
                    var (least, foot) => Spanned(
                        Enumerable.Range(1, units.Precision).Reverse()
                            .Select(halving => (Count: Quantities.Resolution(DistanceDisplayMode.Fractional, halving, units.LengthUnit).Inches, Divisions: 2))
                            .Concat(s_inches)
                            .Append((foot, 12))
                            .Select(row => Divided(row, least))
                            .Concat(Decades(1).Skip(1).Select(row => (Count: row.Count * foot, row.Divisions))),
                        count => Quantities.As(Length.FromInches(count), units.LengthUnit),
                        s_lengths,
                        span),
                },
        };

    // --- [ANGLES]

    private static readonly Angle s_second = Angle.FromArcseconds(1);

    private static readonly Seq<(QuantityValue Count, int Divisions)> s_degrees = [(1, 5), (2, 4), (5, 5), (10, 5), (15, 3), (30, 6), (45, 3), (90, 6), (180, 6), (360, 4)];

    private static readonly Seq<(QuantityValue Count, int Divisions)> s_sexagesimal = [
        (s_second.Degrees, 1), (Angle.FromArcseconds(5).Degrees, 5), (Angle.FromArcseconds(15).Degrees, 3), (Angle.FromArcseconds(30).Degrees, 6),
        (Angle.FromArcminutes(1).Degrees, 4), (Angle.FromArcminutes(5).Degrees, 5), (Angle.FromArcminutes(15).Degrees, 3), (Angle.FromArcminutes(30).Degrees, 6),
    ];

    private static readonly Seq<string> s_points = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"];

    public static Seq<Graduation> Angular(DocObjects.DimensionStyle.AngleDisplayFormat display) =>
        display switch {
            DocObjects.DimensionStyle.AngleDisplayFormat.DecimalDegrees => (Rows: Decades(s_second.Degrees).TakeWhile(static row => row.Count < 1) + s_degrees, Unit: AngleUnit.Degree),
            DocObjects.DimensionStyle.AngleDisplayFormat.DegMinSec => (Rows: s_sexagesimal + s_degrees, Unit: AngleUnit.Degree),
            DocObjects.DimensionStyle.AngleDisplayFormat.Radians => (Rows: Decades(s_second.Radians), Unit: AngleUnit.Radian),
            DocObjects.DimensionStyle.AngleDisplayFormat.Grads => (Rows: Decades(s_second.Gradians), Unit: AngleUnit.Gradian),
        } switch {
            var (rows, unit) => Spanned(rows, count => Angle.From(count, unit).Radians.ToDouble(), new ValueFormat.Angle(display), Angle.FromRevolutions(1).Radians.ToDouble()),
        };

    public static Seq<Graduation> Compass(DocObjects.DimensionStyle.AngleDisplayFormat display) =>
        Angle.FromRevolutions(QuantityValue.FromTerms(1, s_points.Count)).Radians.ToDouble() switch {
            var point => Angular(display).Filter(row => row.Step < point).Add(new Graduation(point, 3, new ValueFormat.Item(s_points))),
        };

    // --- [TIME]

    private static readonly Seq<(Duration Step, int Divisions)> s_clock = [
        (Duration.FromSeconds(1), 4), (Duration.FromSeconds(5), 5), (Duration.FromSeconds(10), 5), (Duration.FromSeconds(15), 3), (Duration.FromSeconds(30), 6),
        (Duration.FromMinutes(1), 6), (Duration.FromMinutes(5), 5), (Duration.FromMinutes(10), 5), (Duration.FromMinutes(15), 3), (Duration.FromMinutes(30), 6),
        (Duration.FromHours(1), 4),
    ];

    public static Seq<Graduation> Time() =>
        new ValueFormat.Split(Piece(Duration.FromMinutes(1).TotalSeconds, ":"), Piece(Duration.FromHours(1).TotalMinutes, ":")) switch {
            var clock => s_clock.Map(row => new Graduation(row.Step.TotalSeconds, row.Divisions, clock)),
        };
}
