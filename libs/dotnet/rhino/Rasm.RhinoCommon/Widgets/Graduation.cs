using System.Collections.Concurrent;
using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Presentation.Editing.Quantities;
using Rhino;
using Rhino.UI;
using SuperLinq;
using UnitsNet;
using UnitsNet.Units;
using static Rhino.DocObjects.DimensionStyle;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Graduation(double Step, ReadoutFormat Format) {

    // --- [MARKS]

    public Seq<Scalar> Marks { get; init; }

    // --- [SERIES]

    private static readonly Seq<int> s_mantissas = [1, 2, 5];

    private static readonly int s_greatest = (int)Math.Floor(Math.Log10(double.MaxValue));

    private static readonly int s_decades = (int)Math.Floor(-Math.Log10(double.BitIncrement(1d) - 1d));

    private static IEnumerable<QuantityValue> Decades(QuantityValue least)
        => SuperEnumerable.Sequence((int)Math.Floor(Math.Log10(least.ToDouble())), int.Min((int)Math.Floor(Math.Log10(least.ToDouble())) + s_decades, s_greatest))
            .SelectMany(static power => s_mantissas.AsEnumerable().Select(mantissa => QuantityValue.FromPowerOfTen(mantissa, power)))
            .SkipWhile(count => count < least);

    private static Seq<Graduation> Series(IEnumerable<QuantityValue> rows, Func<QuantityValue, double> value, ReadoutFormat format)
        => toSeq(rows.Select(count => new Graduation(value(count), format)).TakeWhile(static row => double.IsFinite(row.Step)));

    // --- [NUMBERS]

    private static readonly ConcurrentDictionary<(int Decimals, ReadoutFormat Format), Seq<Graduation>> s_numbers = [];

    public static Seq<Graduation> Number(int decimals, ReadoutFormat format)
        => s_numbers.GetOrAdd((int.Clamp(decimals, -s_greatest, s_greatest), format), static key =>
            Series(Decades(QuantityValue.FromPowerOfTen(1, -key.Decimals)), static count => count.ToDouble(), key.Format));

    public static Seq<Graduation> Stations(DocumentUnits units, double interval)
        => Number(units.Resolution.Precision(DistanceDisplayMode.Decimal, units.Length), new ReadoutFormat.Split(new SplitPiece(interval, "+")));

    // --- [LENGTHS]

    private static readonly ReadoutFormat s_lengths = new Notation.Spatial();

    private static readonly QuantityValue s_foot = UnitsNet.Length.FromFeet(1).Inches;

    private static readonly Seq<QuantityValue> s_inches = [1, 3, 6, s_foot];

    private static readonly ConcurrentDictionary<DocumentUnits, Seq<Graduation>> s_fractional = [];

    public static Seq<Graduation> Linear(DocumentUnits units)
        => units.Display switch {
            DistanceDisplayMode.Decimal => Number(units.Precision, s_lengths),
            DistanceDisplayMode.Fractional or DistanceDisplayMode.FeetInches => s_fractional.GetOrAdd(units, static units =>
                toSeq(Enumerable.Range(1, units.Precision).Reverse().Select(halving => new Graduation(
                    Quantities.As(Resolution.Of(units.Display, halving, units.Length).Length, units.Length), s_lengths)))
                + (units.Display is DistanceDisplayMode.FeetInches
                    ? Series(s_inches.AsEnumerable().Concat(Decades(1).Skip(1).Select(static count => count * s_foot)),
                        count => Quantities.As(UnitsNet.Length.FromInches(count), units.Length), s_lengths)
                    : Number(0, s_lengths))),
        };

    public static Graduation Linear(DocumentUnits units, double minimum)
        => Linear(units).Find(tick => tick.Step >= minimum).IfNone(() => new Graduation(minimum, s_lengths));

    // --- [ANGLES]

    private static readonly Angle s_second = Angle.FromArcseconds(1);

    private static readonly Seq<QuantityValue> s_degrees = [1, 2, 5, 10, 15, 30, 45, 90, 180, 360];

    private static readonly Seq<string> s_points = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"];

    private static readonly double s_turn = Angle.FromRevolutions(1).Radians.ToDouble();

    private static readonly double s_point = s_turn / s_points.Count;

    private static readonly FrozenDictionary<AngleDisplayFormat, Seq<Graduation>> s_angular = Seq<(AngleDisplayFormat Display, Seq<Graduation> Rows)>(
        (AngleDisplayFormat.DecimalDegrees, Turned(Decades(s_second.Degrees).TakeWhile(static count => count < 1).Concat(s_degrees), AngleUnit.Degree)),
        (AngleDisplayFormat.DegMinSec, Turned([
            s_second.Degrees, Angle.FromArcseconds(5).Degrees, Angle.FromArcseconds(15).Degrees, Angle.FromArcseconds(30).Degrees,
            Angle.FromArcminutes(1).Degrees, Angle.FromArcminutes(5).Degrees, Angle.FromArcminutes(15).Degrees, Angle.FromArcminutes(30).Degrees,
            .. s_degrees,
        ], AngleUnit.Degree)),
        (AngleDisplayFormat.Radians, Turned(Decades(s_second.Radians), AngleUnit.Radian)),
        (AngleDisplayFormat.Grads, Turned(Decades(s_second.Gradians), AngleUnit.Gradian))).ToFrozenDictionary(static row => row.Display, static row => row.Rows);

    private static readonly FrozenDictionary<AngleDisplayFormat, Seq<Graduation>> s_compass = s_angular.ToFrozenDictionary(
        static row => row.Key,
        static row => toSeq(row.Value.AsEnumerable().TakeWhile(static graduation => graduation.Step < s_point).Append(new Graduation(s_point, new ReadoutFormat.Named(s_points)))));

    private static Seq<Graduation> Turned(IEnumerable<QuantityValue> rows, AngleUnit measured)
        => toSeq(Series(rows, count => Angle.From(count, measured).Radians.ToDouble(), new Notation.Angle(measured)).AsEnumerable().TakeUntil(static row => row.Step >= s_turn));

    public static Seq<Graduation> Angular(AngleDisplayFormat display) => s_angular[display];

    public static Seq<Graduation> Angular(RhinoDoc document) {
        using Rhino.DocObjects.DimensionStyle style = document.DimStyles.Current;
        return Angular(style.AngleFormat);
    }

    public static Seq<Graduation> Compass(AngleDisplayFormat display) => s_compass[display];

    // --- [TIME]

    private static readonly Seq<NodaTime.Duration> s_clock = [
        NodaTime.Duration.FromSeconds(1), NodaTime.Duration.FromSeconds(5), NodaTime.Duration.FromSeconds(10), NodaTime.Duration.FromSeconds(15), NodaTime.Duration.FromSeconds(30),
        NodaTime.Duration.FromMinutes(1), NodaTime.Duration.FromMinutes(5), NodaTime.Duration.FromMinutes(10), NodaTime.Duration.FromMinutes(15), NodaTime.Duration.FromMinutes(30),
        NodaTime.Duration.FromHours(1),
    ];

    public static Seq<Graduation> Time { get; } = s_clock.Map(static step => new Graduation(step.TotalSeconds, new ReadoutFormat.Split(ReadoutFormat.Clock))).Strict();
}
