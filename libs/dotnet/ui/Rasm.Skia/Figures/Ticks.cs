using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using MathNet.Numerics;
using NodaTime;
using NodaTime.Text;
using NodaTime.TimeZones;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using UnitsNet.Units;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct Tick(float Value, bool Major) {
    [Description("Multiples of an interval through an extent, every nth of them major, as the contour lines of a map are stated")]
    public static Seq<Tick> Every(float interval, int nth, DataExtent extent)
        => extent.Range.Map(range => toSeq(ScaleTicks.Ranks(Math.Ceiling((double)range.Low / interval), Math.Floor((double)range.High / interval))
            .Select(rank => new Tick(Samples.Canonical((float)(rank * interval)), rank % int.Max(1, nth) is 0d))).Strict()).IfNone([]);
}

internal sealed class ScaleTicks(Axis axis, Scale scale) {
    private const double Densest = 1e6d;
    private const int TickDigits = 6;
    private const int ReadoutDigits = 3;

    private static readonly Seq<(int Mantissa, int Shift, int Divisions)> s_decade = [(1, 0, 5), (2, 0, 4), (5, 0, 5), (1, 1, 5)];
    private static readonly Seq<(double Step, int Divisions)> s_sixtieths = [(1d, 5), (2d, 4), (5d, 5), (10d, 5), (15d, 3), (30d, 3)];
    private static readonly Seq<(double Step, int Divisions)> s_degrees = [.. s_sixtieths, (45d, 3), (90d, 3), (180d, 4), (360d, 4)];
    private static readonly Seq<(double Step, int Divisions)> s_clock = [
        .. s_sixtieths, .. s_sixtieths.Map(static row => (row.Step * NodaConstants.SecondsPerMinute, row.Divisions)),
        (3_600d, 4), (7_200d, 4), (10_800d, 3), (21_600d, 6), (43_200d, 4), (86_400d, 4),
    ];

    private double Unit { get; } = scale.Stepped(1d).Step is > 0d and < double.PositiveInfinity and var size ? size : 1d;

    private double Pitch => scale.Step is > 0d and < double.PositiveInfinity and var step ? step : 0d;

    private double Origin => double.IsFinite(scale.Origin) ? scale.Origin : 0d;

    private double Reference => scale.Origin is > 0d and < double.PositiveInfinity and var origin ? origin : Unit;

    private Seq<(double Step, int Divisions)> Ladder
        => scale.Notation switch {
            Notation.Time => s_clock,
            Notation.Angle { Unit: AngleUnit.Degree } => s_degrees,
            Notation.Number or Notation.Spatial or Notation.Angle or Notation.Physical => [],
        };

    // --- [INTERVALS]

    internal static double Share(float least) => double.Clamp(double.MinNumber(least, 1d), 1d / Densest, 1d);

    internal static IEnumerable<double> Ranks(double first, double last)
        => Enumerable.Range(0, last - first is >= 0d and <= Densest and var count ? (int)count + 1 : 0).Select(offset => first + offset);

    internal static Option<(double Step, int Divisions)> Nice(double least, Seq<(double Step, int Divisions)> ladder = default) {
        double most = ladder.Last.Map(static row => row.Step).IfNone(1d);
        return least <= 1d ? Decade(least)
            : ladder.Find(row => Reaches(row.Step, least)) || Decade(least / most).Map(held => (Step: held.Step * most, held.Divisions));

        static Option<(double Step, int Divisions)> Decade(double least)
            => Some(Math.Floor(Math.Log10(least))).Filter(double.IsFinite).Map(static held => (int)held)
                .Bind(power => s_decade.Map(row => (
                        Step: row.Mantissa * Math.Pow(10d, int.Max(0, power + row.Shift)) / Math.Pow(10d, int.Max(0, -power - row.Shift)), row.Divisions))
                    .Find(held => double.IsFinite(held.Step) && Reaches(held.Step, least)));

        static bool Reaches(double step, double least) => step >= least || (float)step == (float)least;
    }

    private Option<(double Step, int Divisions)> Interval(float least) {
        double needed = double.Max(double.Max(Share(least) * Math.Abs((double)axis.Domain.Span), axis.Quantum), Pitch);
        return (Nice(needed / Unit, Ladder).Map(nice => (Step: nice.Step * Unit, nice.Divisions)).Filter(nice => Lands(nice.Step))
                || Nice(needed / Pitch).Map(nice => (Step: nice.Step * Pitch, nice.Divisions)))
            .Map(nice => (nice.Step, Divisions: Lands(nice.Step / nice.Divisions) ? nice.Divisions : 1));

        bool Lands(double step)
            => Pitch is 0d || (step / Pitch is var count && double.Round(count) is >= 1d and var whole && Precision.AlmostEqualRelative(count, whole, 1e-6d));
    }

    internal float Snapped(float value, int steps, float least) => axis.Rounded(value, steps, Interval(least).Map(static nice => nice.Step), Origin);

    // --- [DOMAINS]

    internal static Fin<AxisRange> Domain(Scale scale, DataExtent extent) {
        (double low, double high) = scale.Usual.IfNone(scale.Ends);
        return scale.Curve switch {
            ScaleCurve.Periodic { Period: var period } => AxisRange.Validated((float)scale.Limits.Low, (float)(scale.Limits.Low + period)),
            ScaleCurve.Log { Base: var radix } => Stated(extent.Positive, AxisRange.Validated(1f, (float)Above(radix))),
            ScaleCurve.Linear or ScaleCurve.Power or ScaleCurve.SymmetricLog => Stated(extent.Range, AxisRange.Unit),
        };

        Fin<AxisRange> Stated(Option<AxisRange> data, Fin<AxisRange> empty)
            => AxisRange.Validated((float)low, (float)high).BindFail(_ => data.Map<Fin<AxisRange>>(range => new ScaleTicks(range, scale).Outward()).IfNone(empty));
    }

    private AxisRange Outward() {
        (double low, double high) = scale.Curve is ScaleCurve.Log { Base: var radix } ? WholePowers(Above(radix)) : WholeSteps();
        return AxisRange.Validated((float)double.Max(low, scale.Limits.Low), (float)double.Min(high, scale.Limits.High)).IfFail(axis.Domain);

        (double Low, double High) WholePowers(double radix) {
            double first = Math.Floor(Power(axis.Domain.Low, radix));
            double last = double.Max(first + 1d, Math.Ceiling(Power(axis.Domain.High, radix)));
            return (double.Max(float.Epsilon, Reference * Math.Pow(radix, first)), double.Min(float.MaxValue, Reference * Math.Pow(radix, last)));
        }

        (double Low, double High) WholeSteps()
            => Interval(0.1f).Map(nice => (
                Low: Origin + Math.Floor((axis.Domain.Low - Origin) / nice.Step) * nice.Step,
                High: Origin + Math.Ceiling((axis.Domain.High - Origin) / nice.Step) * nice.Step)).IfNone((axis.Domain.Low, axis.Domain.High));
    }

    // --- [TICKS]

    internal Seq<Tick> Ticks(float least)
        => Marked(scale.Curve switch {
            ScaleCurve.Linear => Regular(least),
            ScaleCurve.Power => axis.Separated(Regular(least), least),
            ScaleCurve.SymmetricLog { Threshold: var threshold } => SymmetricPowers(threshold, least),
            ScaleCurve.Log { Base: var radix } => Powers(Above(radix), least),
            ScaleCurve.Periodic => Turn(least),
        }, least);

    private Seq<Tick> Marked(Seq<Tick> ticks, float least) {
        Seq<float> marks = scale.Detents.Bind(mark => scale.Signed ? Seq(mark.At, -mark.At) : Seq(mark.At))
            .Map(static at => Samples.Canonical((float)at)).Filter(axis.Domain.Contains).Distinct().Strict();
        return marks.IsEmpty ? ticks : toSeq((marks.Map(static at => new Tick(at, Major: true)) + ticks.Filter(Clears))
            .DistinctBy(static tick => tick.Value).OrderBy(static tick => tick.Value).ToArray());

        bool Clears(Tick tick) => !tick.Major || marks.ForAll(at => Math.Abs((double)axis.Fraction(tick.Value) - axis.Fraction(at)) >= Share(least));
    }

    private Seq<Tick> Regular(float least)
        => Interval(least).Map(nice => {
            int divisions = nice.Step / nice.Divisions >= axis.Quantum && Math.Abs((double)axis.Domain.Span) * nice.Divisions / nice.Step < Densest - 2d ? nice.Divisions : 1;
            double minor = nice.Step / divisions;
            (float low, float high) = (axis.Domain.Low, axis.Domain.High);
            double first = Math.Ceiling((((double)low + float.BitDecrement(low)) / 2d - Origin) / minor);
            double last = Math.Floor((((double)high + float.BitIncrement(high)) / 2d - Origin) / minor);
            return toSeq(from rank in Ranks(double.Max(first, Math.Floor((low - Origin) / minor) - 1d), double.Min(last, Math.Ceiling((high - Origin) / minor) + 1d))
                         let value = Samples.Canonical((float)(Origin + rank * minor))
                         where axis.Domain.Contains(value)
                         select new Tick(value, rank % divisions is 0d)).Strict();
        }).IfNone([]);

    private Seq<Tick> Turn(float least) {
        double turn = Math.Abs((double)axis.Domain.Span);
        return Regular(least).Filter(tick => Math.Abs((double)axis.Domain.To - tick.Value) / turn is var rest
            && (tick.Major ? rest >= Share(least) * (1d - 1e-6d) : rest > 1e-6d)).Strict();
    }

    private Seq<Tick> SymmetricPowers(double threshold, float least) {
        double apart = Share(least) * axis.Depth;
        double decades = Math.Max(1d, Math.Ceiling(apart / Constants.Ln10));
        int powers = int.CreateSaturating(Math.Max(0d, Math.Floor(Math.Log10(Math.Abs(float.MaxMagnitude(axis.Domain.From, axis.Domain.To)) / threshold) / decades) + 2d));
        int multiples = decades is 1d && Math.Log(11d / 10d) >= apart ? 9 : 1;
        Seq<Tick> ticks = toSeq((
            from rank in Enumerable.Range(-powers, 2 * powers + 1)
            from multiple in Enumerable.Range(1, rank is 0 ? 1 : multiples)
            let at = rank is 0 ? 0f : Samples.Canonical((float)Math.CopySign(multiple * threshold * Math.Pow(10d, decades * (int.Abs(rank) - 1)), rank))
            where axis.Domain.Contains(at)
            select new Tick(at, multiple is 1)).DistinctBy(static tick => tick.Value).OrderBy(static tick => tick.Value).ToArray());
        return axis.Separated(ticks.Filter(static tick => tick.Major).Skip(2).Any() ? ticks : Regular(least), least);
    }

    private Seq<Tick> Powers(double radix, float least) {
        double apart = Share(least) * axis.Depth;
        double stride = double.Max(1d, Math.Ceiling(apart));
        double first = Math.Floor(Power(axis.Domain.Low, radix) / stride);
        double last = Math.Floor(Power(axis.Domain.High, radix) / stride);
        double multiples = stride is 1d && SpecialFunctions.Log1p(1d / (radix - 1d)) / Math.Log(radix) >= apart
            ? double.Min(Math.Ceiling(radix) - 1d, Densest / double.Max(1d, last - first + 1d)) : 1d;
        Seq<Tick> ticks = toSeq((from rank in Ranks(first, last)
                                 let power = Reference * Math.Pow(radix, rank * stride)
                                 from multiple in Ranks(1d, multiples)
                                 let at = (float)(multiple * power)
                                 where axis.Domain.Contains(at)
                                 select new Tick(at, multiple is 1d)).DistinctBy(static tick => tick.Value)).Strict();
        int majors = ticks.Count(static tick => tick.Major);
        return majors >= 2 || (majors is 1 && axis.Depth >= 1d) ? ticks : axis.Separated(Regular(least), least);
    }

    private double Power(float value, double radix) {
        double exponent = Math.Log(value / Reference, radix);
        double integer = double.Round(exponent, MidpointRounding.ToEven);
        return (float)(Reference * Math.Pow(radix, integer)) == value ? integer : exponent;
    }

    private static double Above(double radix) => double.Max(radix, 1d / radix);

    // --- [TEXT]

    internal Func<float, string> Written(QuantityFormat format, Option<float> least) {
        QuantityFormat grouped = format with { Grouped = true };
        bool plain = scale.Notation == Scale.Free.Notation;
        bool stated = least.IsNone && (Pitch > 0d || (scale.Notation is Notation.Number && !plain));
        Notation even = stated ? scale.Notation : Interval(least.IfNone(Axis.Resolution)).Map(nice => scale.Stepped(nice.Step / Unit).Notation).IfNone(scale.Notation);
        bool leads = !stated && (scale.Curve is ScaleCurve.Log or ScaleCurve.SymmetricLog);
        return value => (scale.DetentAt(value).Map(static mark => mark.Title) || Exponent(value))
            .IfNone(() => grouped.Write(leads ? Leading(Math.Abs((double)value) / Unit) : even, Samples.Canonical(value)));

        Notation Leading(double size)
            => size is > 0d and < double.PositiveInfinity
                && Math.Pow(10d, Math.Floor(Math.Log10(size)) + 1d - (least.IsSome ? TickDigits : ReadoutDigits)) is > 0d and var grain
                ? scale.Stepped(Math.Round(size / grain, MidpointRounding.ToEven) * grain).Notation : even;

        Option<string> Exponent(float value)
            => plain && scale.Curve is ScaleCurve.Log { Base: var radix } && value is > 0f and < float.PositiveInfinity
                && Power(value, Above(radix)) is var power && double.IsInteger(power)
                ? Reference is 1d
                    ? Above(radix).ToString(format.Culture) + string.Concat(int.CreateSaturating(power).ToString(CultureInfo.InvariantCulture)
                        .Select(static digit => digit is '-' ? '⁻' : "⁰¹²³⁴⁵⁶⁷⁸⁹"[digit - '0']))
                    : format.Culture.Figure(int.CreateSaturating(power), "+0;-0;0")
                : None;
    }
}

internal sealed class CalendarTicks(Axis.Time axis) {
    private static readonly LocalDateTime s_epoch = new LocalDate(0, 1, 1).AtMidnight();

    private static readonly Seq<(PeriodUnits Unit, int Count)> s_steps =
        from row in Seq<(PeriodUnits Unit, Seq<int> Counts)>(
            (PeriodUnits.Milliseconds, [1, 2, 5, 10, 20, 50, 100, 200, 500]),
            (PeriodUnits.Seconds, [1, 5, 15, 30]), (PeriodUnits.Minutes, [1, 5, 15, 30]), (PeriodUnits.Hours, [1, 3, 6, 12]),
            (PeriodUnits.Days, [1, 2]), (PeriodUnits.Weeks, [1]), (PeriodUnits.Months, [1, 3, 6]))
        from count in row.Counts
        select (row.Unit, count);

    internal Seq<Tick> Ticks(float least) {
        ((PeriodUnits Unit, int Count) major, Option<(PeriodUnits Unit, int Count)> minor) = Intervals(least);
        return toSeq(minor.ToSeq().Prepend(major)
            .SelectMany((step, rank) => Placed(step).Map(at => new Tick(at, rank is 0)))
            .DistinctBy(static tick => tick.Value)
            .OrderBy(static tick => tick.Value)
            .ToArray());
    }

    private ((PeriodUnits Unit, int Count) Major, Option<(PeriodUnits Unit, int Count)> Minor) Intervals(float least) {
        LocalDateTime low = Moment(axis.Domain.Low).InZone(axis.Zone).LocalDateTime;
        Instant start = Placing(low);
        double need = double.Max(ScaleTicks.Share(least) * Math.Abs((double)axis.Domain.Span), axis.Quantum);
        double Length(PeriodUnits units, int count) => units switch {
            PeriodUnits.Milliseconds or PeriodUnits.Seconds or PeriodUnits.Minutes or PeriodUnits.Hours => Stride(units, count).ToDuration().TotalSeconds,
            _ => (Placing(low.Plus(Stride(units, count))) - start).TotalSeconds,
        };
        int first = s_steps.TakeWhile(step => Length(step.Unit, step.Count) < need).Count;
        return first < s_steps.Count
            ? (s_steps[first], s_steps.Take(first).Last)
            : ScaleTicks.Nice(need / Length(PeriodUnits.Years, 1)).Match(
                Some: step => ((PeriodUnits.Years, int.Max(1, int.CreateSaturating(Math.Ceiling(step.Step)))),
                    step.Step > 1d ? Some((PeriodUnits.Years, int.Max(1, int.CreateSaturating(step.Step / step.Divisions)))) : s_steps.Last),
                None: () => ((PeriodUnits.Years, 1), s_steps.Last));
    }

    private Seq<float> Placed((PeriodUnits Unit, int Count) step) {
        (Instant start, Instant end) = (Moment(axis.Domain.Low), Moment(axis.Domain.High));
        return toSeq((step.Unit is PeriodUnits.Milliseconds ? Subsecond() : WallClock())
            .Where(moment => moment >= start && moment <= end).Select(moment => (float)(moment - axis.Origin).TotalSeconds));

        IEnumerable<long> Offsets(long low, long high)
            => ScaleTicks.Ranks(Math.Ceiling((double)low / step.Count), Math.Floor((double)high / step.Count)).Select(rank => (long)rank * step.Count);

        IEnumerable<Instant> Subsecond() {
            Instant anchor = Instant.FromUnixTimeSeconds(start.ToUnixTimeSeconds());
            (long low, long high) = ((long)Math.Floor((start - anchor).TotalMilliseconds), (long)Math.Ceiling((end - anchor).TotalMilliseconds));
            return Offsets(low, high).Select(milliseconds => anchor + NodaTime.Duration.FromMilliseconds(milliseconds));
        }

        IEnumerable<Instant> WallClock() {
            Offset[] offsets = [.. axis.Zone.GetZoneIntervals(start, end + NodaTime.Duration.Epsilon).Select(static interval => interval.WallOffset)];
            (Offset minOffset, Offset maxOffset) = (offsets.Min(), offsets.Max());
            LocalDateTime epoch = step.Unit switch {
                PeriodUnits.Seconds or PeriodUnits.Minutes or PeriodUnits.Hours => start.WithOffset(minOffset).Date.AtMidnight(),
                PeriodUnits.Weeks => s_epoch.With(DateAdjusters.PreviousOrSame(axis.WeekStart)),
                _ => s_epoch,
            };
            long Elapsed(Instant at, Offset offset) => Period.Between(epoch, at.WithOffset(offset).LocalDateTime, step.Unit).ToBuilder()[step.Unit];
            return Offsets(Elapsed(start, minOffset), Elapsed(end, maxOffset))
                .Select(count => epoch.Plus(Stride(step.Unit, count)))
                .Select(axis.Zone.MapLocal)
                .SelectMany<ZoneLocalMapping, ZonedDateTime>(static mapping => mapping.Count switch {
                    2 => [mapping.First(), mapping.Last()],
                    _ => [Resolvers.LenientResolver(mapping)],
                })
                .Select(static at => at.ToInstant());
        }
    }

    private Instant Placing(LocalDateTime local) => local.InZoneLeniently(axis.Zone).ToInstant();

    private Instant Moment(float seconds) => axis.Origin + NodaTime.Duration.FromSeconds(seconds);

    private static Period Stride(PeriodUnits units, long count) => new PeriodBuilder { [units] = count }.Build();

    // --- [TEXT]

    internal Func<float, string> Written(QuantityFormat format, float least) {
        string longTime = format.Culture.DateTimeFormat.LongTimePattern;
        PeriodUnits units = Intervals(least).Major.Unit;
        LocalDateTimePattern pattern = LocalDateTimePattern.Create(units switch {
            PeriodUnits.Milliseconds => longTime.Contains("ss", StringComparison.Ordinal)
                ? longTime.Replace("ss", "ss.fff", StringComparison.Ordinal) : "HH:mm:ss.fff",
            PeriodUnits.Seconds => longTime,
            PeriodUnits.Minutes or PeriodUnits.Hours => format.Culture.DateTimeFormat.ShortTimePattern,
            PeriodUnits.Days or PeriodUnits.Weeks => format.Culture.DateTimeFormat.MonthDayPattern,
            PeriodUnits.Months => format.Culture.DateTimeFormat.YearMonthPattern,
            _ => "uuuu",
        }, format.Culture);
        return value => float.IsFinite(value) ? Label(Moment(axis.Constrained(value)).InZone(axis.Zone)) : format.Culture.Figure(value);

        string Label(ZonedDateTime at) {
            string label = pattern.Format(at.LocalDateTime);
            return format.Culture.WithDigits(units is PeriodUnits.Milliseconds or PeriodUnits.Seconds or PeriodUnits.Minutes or PeriodUnits.Hours
                && axis.Zone.MapLocal(at.LocalDateTime).Count is 2 ? string.Create(format.Culture, $"{label} {at.Offset}") : label);
        }
    }
}
