using System.Collections.Concurrent;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Editing.Quantities;
using Rhino;
using Rhino.UI;
using SuperLinq;
using UnitsNet;
using UnitsNet.Units;
using static Rhino.DocObjects.DimensionStyle;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Graduation(double Step, ReadoutFormat Format) {

    // --- [MARKS]

    public Seq<Drawing.Scalar> Marks { get; init; }

    // --- [SERIES]

    private static readonly Seq<int> s_mantissas = [1, 2, 5];
    private static readonly int s_greatest = (int)double.Floor(double.Log10(double.MaxValue));
    private static readonly int s_decades = (int)double.Floor(-double.Log10(double.BitIncrement(1d) - 1d));
    private static readonly ConcurrentDictionary<(int First, QuantityValue Unit), Seq<double>> s_numbers = [];

    private static QuantityValue UnitSize(ReadoutFormat format)
        => format is ReadoutFormat.Measured { Notation: Notation.Physical or Notation.Angle } measured
            ? measured.Notation.UnitInfo.Map(static unit => unit.ConversionToBase switch {
                { Exponent: 1, NestedFunction: null, Coefficient: var slope } => QuantityValue.Abs(slope),
                _ => QuantityValue.One,
            }).IfNone(QuantityValue.One)
            : QuantityValue.One;

    private static Seq<double> Decades(int first, QuantityValue unit)
        => s_numbers.GetOrAdd((first, unit), static key => toSeq(Enumerable.Sequence(key.First, key.First + s_decades, 1))
            .Bind(power => s_mantissas.Map(mantissa => (QuantityValue.FromPowerOfTen(mantissa, power) * key.Unit).ToDouble()))
            .TakeWhile(double.IsFinite).Filter(static step => step > 0d).Strict());

    private static Seq<Graduation> Series(Seq<double> steps, ReadoutFormat format)
        => steps.Map(step => new Graduation(step, format));

    // --- [NUMBERS]

    public static Seq<Graduation> Number(int decimals, ReadoutFormat format)
        => Series(Decades(-int.Clamp(decimals, -s_greatest, s_greatest), UnitSize(format)), format);

    public static Seq<Graduation> AtLeast(double minimum, ReadoutFormat format) {
        QuantityValue unit = UnitSize(format);
        return minimum is > 0d and < double.PositiveInfinity && unit.ToDouble() is > 0d and < double.PositiveInfinity and var size
            ? Series(Decades((int)double.Floor(double.Log10(minimum) - double.Log10(size)), unit).Filter(step => step >= minimum), format)
            : [];
    }

    public static Seq<Graduation> Dyadic(double start, int from, int to, ReadoutFormat format) {
        return start is > 0d and < double.PositiveInfinity ? Series(Powers(double.ILogB(start)), format) : [];

        Seq<double> Powers(int exponent) {
            int first = int.Max(from, double.ILogB(double.Epsilon) - exponent);
            int last = int.Min(to, double.ILogB(double.MaxValue) - exponent);
            return first <= last ? toSeq(Enumerable.Sequence(first, last, 1)).Map(power => double.ScaleB(start, power)) : [];
        }
    }

    // --- [SPACING]

    internal static Option<double> Fitted(Seq<Graduation> graduations, double at, double spacing, Func<double, Option<Point2d>> project)
        => project(at).Bind(origin => graduations.Filter(static tick => tick.Marks.IsEmpty && tick.Step is > 0d and < double.PositiveInfinity)
            .Map(static tick => tick.Step).Find(step => {
                Seq<Point2d> neighbors = Seq(at + step, at - step).Filter(double.IsFinite).Choose(project);
                return !neighbors.IsEmpty && neighbors.ForAll(point => point.DistanceTo(origin) >= spacing);
            }));

    // --- [LENGTHS]

    private static readonly ReadoutFormat s_lengths = new Notation.Spatial();

    private static readonly Seq<double> s_inches = Seq(1d, 3d, 6d) + Decades(0, UnitsNet.Length.FromFeet(1).Inches);

    public static Seq<Graduation> Linear(DocumentUnits units) => Linear(units, s_lengths);

    public static Seq<Graduation> Linear(DocumentUnits units, ReadoutFormat format) {
        Seq<Graduation> Fractional(double whole, Seq<double> multiples)
            => Dyadic(whole, -units.Precision, -1, format) + Series(multiples.Map(count => count * whole), format);

        return units.Display switch {
            DistanceDisplayMode.Decimal => Series(Decades(-units.Precision, QuantityValue.One), format),
            DistanceDisplayMode.Fractional => Fractional(1d, Decades(0, QuantityValue.One)),
            DistanceDisplayMode.FeetInches => Fractional(Rhino.LengthUnit.Scale(in Rhino.LengthUnit.Inches, units.Length), s_inches),
        };
    }

    public static Seq<Graduation> Stations(DocumentUnits units, double interval)
        => Linear(units, new ReadoutFormat.Split(new SplitPiece(interval, "+")));

    public static Graduation Linear(DocumentUnits units, double minimum)
        => Linear(units).Find(tick => tick.Step >= minimum).IfNone(() => new Graduation(minimum, s_lengths));

    // --- [ANGLES]

    private static readonly ReadoutFormat s_angle = new Notation.Angle();
    private static readonly Seq<Graduation> s_degrees = Series(Seq(1, 2, 5, 10, 15, 30, 45, 90, 180, 360)
        .Map(static count => Angle.FromDegrees(count).Radians.ToDouble()), s_angle);

    private static readonly Seq<int> s_clock = [1, 5, 10, 15, 30];
    private static readonly Seq<int> s_sexagesimal = s_clock.Filter(static divide => divide is not 10);

    private static readonly Seq<string> s_points = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"];

    private static readonly double s_turn = Angle.FromRevolutions(1).Radians.ToDouble();

    private static readonly double s_point = s_turn / s_points.Count;

    private static readonly FrozenDictionary<AngleDisplayFormat, Seq<Graduation>> s_angular = Seq<(AngleDisplayFormat Display, Seq<Graduation> Rows)>(
        (AngleDisplayFormat.DecimalDegrees, Turned(AngleUnit.Degree).TakeWhile(static row => row.Step < s_degrees[0].Step) + s_degrees),
        (AngleDisplayFormat.DegMinSec, Series(s_sexagesimal.Map(static count => Angle.FromArcseconds(count).Radians.ToDouble())
            + s_sexagesimal.Map(static count => Angle.FromArcminutes(count).Radians.ToDouble()), s_angle) + s_degrees),
        (AngleDisplayFormat.Radians, Turned(AngleUnit.Radian)),
        (AngleDisplayFormat.Grads, Turned(AngleUnit.Gradian))).ToFrozenDictionary(static row => row.Display, static row => row.Rows);

    private static readonly FrozenDictionary<AngleDisplayFormat, Seq<Graduation>> s_compass = s_angular.ToFrozenDictionary(
        static row => row.Key,
        static row => row.Value.TakeWhile(static graduation => graduation.Step < s_point).Add(new Graduation(s_point, new ReadoutFormat.Named(s_points))));

    private static Seq<Graduation> Turned(AngleUnit measured)
        => toSeq(AtLeast(Angle.FromArcseconds(1).Radians.ToDouble(), new Notation.Angle(measured)).AsEnumerable().TakeUntil(static row => row.Step >= s_turn));

    public static Seq<Graduation> Angular(AngleDisplayFormat display) => s_angular[display];

    public static Seq<Graduation> Angular(RhinoDoc document) {
        using Rhino.DocObjects.DimensionStyle style = document.DimStyles.Current;
        return Angular(style.AngleFormat);
    }

    public static Seq<Graduation> Compass(AngleDisplayFormat display) => s_compass[display];

    // --- [TIME]

    public static Seq<Graduation> Time { get; } = Series(Seq(1, NodaTime.NodaConstants.SecondsPerMinute)
        .Bind(unit => s_clock.Map(scale => (double)scale * unit))
        .Add(NodaTime.NodaConstants.SecondsPerHour), new ReadoutFormat.Split(ReadoutFormat.Clock)).Strict();
}
