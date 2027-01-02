using System.Collections.Generic;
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
    public static Seq<Tick> Every(float interval, int nth, DataExtent extent)
        => extent.Range.Map(range => toSeq(ScaleTicks.Ranks(Math.Ceiling((double)range.Low / interval), Math.Floor((double)range.High / interval))
            .Select(rank => new Tick(Samples.Canonical((float)(rank * interval)), rank % int.Max(1, nth) is 0d))).Strict()).IfNone([]);
}

internal sealed class ScaleTicks(Axis.Continuous axis) {
    private const double Densest = 1e6d;
    private const int TickDigits = 6;
    private const int ReadoutDigits = 3;

    private static readonly Seq<(int Mantissa, int Shift, int Divisions)> s_decade = [(1, 0, 5), (2, 0, 4), (5, 0, 5), (1, 1, 5)];

    private static readonly Seq<(double Step, int Divisions)> s_sixtieths = [
        .. s_decade.Map(static row => (row.Mantissa * Math.Pow(10d, row.Shift), row.Divisions)), (15d, 3), (30d, 3),
    ];

    private static readonly Seq<(double Step, int Divisions)> s_degrees = [.. s_sixtieths, (45d, 3), (90d, 3), (180d, 4), (360d, 4)];

    private static readonly Seq<(double Step, int Divisions)> s_clock = [
        .. s_sixtieths, .. s_sixtieths.Map(static row => (row.Step * NodaConstants.SecondsPerMinute, row.Divisions)),
        .. Seq<(double Hours, int Divisions)>((1d, 4), (2d, 4), (3d, 3), (6d, 6), (12d, 4), (NodaConstants.HoursPerDay, 4))
            .Map(static row => (row.Hours * NodaConstants.SecondsPerHour, row.Divisions)),
    ];

    private readonly Scale _scale = axis.Scale;

    private double Unit { get; } = axis.Scale.Stepped(1d).Step is > 0d and < double.PositiveInfinity and var size ? size : 1d;

    private double Pitch => _scale.Step is > 0d and < double.PositiveInfinity and var step ? step : 0d;
    private double Origin => double.IsFinite(_scale.Origin) ? _scale.Origin : 0d;
    private double Reference => _scale.Origin is > 0d and < double.PositiveInfinity and var origin ? origin : Unit;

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

    internal float Snapped(float value, int steps, float least) => axis.Rounded(value, steps, Interval(least).Map(static nice => nice.Step), Origin);

    private Option<(double Step, int Divisions)> Interval(float least) {
        double needed = double.Max(double.Max(Share(least) * Math.Abs((double)axis.Domain.Span), axis.Quantum), Pitch);
        return (Nice(needed / Unit, _scale.Notation switch {
            Notation.Time => s_clock,
            Notation.Angle { Unit: AngleUnit.Degree } => s_degrees,
            Notation.Number or Notation.Spatial or Notation.Angle or Notation.Physical => [],
        }).Map(nice => (Step: nice.Step * Unit, nice.Divisions)).Filter(nice => Lands(nice.Step))
                || Nice(needed / Pitch).Map(nice => (Step: nice.Step * Pitch, nice.Divisions)))
            .Map(nice => (nice.Step, Divisions: Lands(nice.Step / nice.Divisions) ? nice.Divisions : 1));

        bool Lands(double step)
            => Pitch is 0d || (step / Pitch is var count && double.Round(count, MidpointRounding.ToEven) is >= 1d and var whole && count.AlmostEqualRelative(whole, 1e-6d));
    }

    // --- [DOMAINS]

    internal static Fin<AxisRange> Domain(Scale scale, DataExtent extent) {
        (double low, double high) = scale.Usual.IfNone(scale.Ends);
        return scale.Curve switch {
            ScaleCurve.Periodic { Period: var period } => AxisRange.Validated((float)scale.Limits.Low, (float)(scale.Limits.Low + period)),
            ScaleCurve.Log { Base: var radix } => Stated(extent.Positive, AxisRange.Validated(1f, (float)Above(radix))),
            ScaleCurve.Linear or ScaleCurve.Power or ScaleCurve.SymmetricLog => Stated(extent.Range, AxisRange.Unit),
        };

        Fin<AxisRange> Stated(Option<AxisRange> data, Fin<AxisRange> empty)
            => AxisRange.Validated((float)low, (float)high).BindFail(_ => data.Map<Fin<AxisRange>>(range => new ScaleTicks(new Axis.Continuous(range, scale)).Outward()).IfNone(empty));
    }

    private AxisRange Outward() {
        (double low, double high) = _scale.Curve is ScaleCurve.Log { Base: var radix } ? WholePowers(Above(radix)) : WholeSteps();
        return AxisRange.Validated((float)double.Max(low, _scale.Limits.Low), (float)double.Min(high, _scale.Limits.High)).IfFail(axis.Domain);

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
        => axis.Mapping.IsSome ? Shared(least) : Marked(_scale.Curve switch {
            ScaleCurve.Linear => Regular(least),
            ScaleCurve.Power => axis.Separated(Regular(least), least),
            ScaleCurve.SymmetricLog { Threshold: var threshold } => SymmetricPowers(threshold, least),
            ScaleCurve.Log { Base: var radix } => Powers(Above(radix), least),
            ScaleCurve.Periodic => Turn(least),
        }, least);

    private Seq<Tick> Shared(float least) {
        int divisions = int.Max(1, int.CreateSaturating(Math.Floor(1d / Share(least))));
        return axis.Separated(toSeq(Ranks(0d, divisions).Select(index => axis.Snapped(axis.Value((float)(index / divisions)), 0, least)).Distinct().Order()
            .Select(static at => new Tick(at, Major: true))), least);
    }

    private Seq<Tick> Marked(Seq<Tick> ticks, float least) {
        Seq<float> marks = _scale.Detents.Bind(mark => _scale.Signed ? Seq(mark.At, -mark.At) : Seq(mark.At))
            .Map(static at => Samples.Canonical((float)at)).Map(at => axis.Periodic ? axis.Constrained(at) : at).Filter(axis.Domain.Contains).Distinct().Strict();
        if (marks.IsEmpty) return ticks;
        float[] shares = [.. marks];
        axis.Fractions(shares).Sort();
        double distance = Share(least);
        Seq<Tick> spaced = axis.Projected(ticks).Choose(row => !row.Tick.Major || Clears(row.Share) ? Some(row.Tick) : None);
        return toSeq((marks.Map(static at => new Tick(at, Major: true)) + spaced).DistinctBy(static tick => tick.Value).OrderBy(static tick => tick.Value)).Strict();

        bool Clears(float share) {
            int next = ~shares.AsSpan().BinarySearch(share);
            return next >= 0 && (next is 0 || (double)share - shares[next - 1] >= distance) && (next == shares.Length || (double)shares[next] - share >= distance);
        }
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
        bool plain = _scale.Notation == Scale.Free.Notation;
        bool stated = least.IsNone && (Pitch > 0d || (_scale.Notation is Notation.Number && !plain));
        Notation even = stated ? _scale.Notation : Interval(least.IfNone(Axis.Resolution)).Map(nice => _scale.Stepped(nice.Step / Unit).Notation).IfNone(_scale.Notation);
        bool leads = !stated && (_scale.Curve is ScaleCurve.Log or ScaleCurve.SymmetricLog);
        bool turns = axis.Periodic && double.IsFinite(_scale.Low.At);
        return value => {
            double at = turns && float.IsFinite(value) ? _scale.Nearest(value).At : Samples.Canonical(value);
            return (_scale.DetentAt(at).Map(static mark => mark.Title) || Exponent(value))
                .IfNone(() => grouped.Write(leads ? Leading(Math.Abs(at) / Unit) : even, at));
        };

        Notation Leading(double size)
            => size is > 0d and < double.PositiveInfinity
                && Math.Pow(10d, Math.Floor(Math.Log10(size)) + 1d - (least.IsSome ? TickDigits : ReadoutDigits)) is > 0d and var grain
                ? _scale.Stepped(Math.Round(size / grain, MidpointRounding.ToEven) * grain).Notation : even;

        Option<string> Exponent(float value)
            => plain && _scale.Curve is ScaleCurve.Log { Base: var radix } && value is > 0f and < float.PositiveInfinity
                && Power(value, Above(radix)) is var power && double.IsInteger(power)
                ? (Reference, format.Culture.WithDigits("0")) switch {
                    (1d, "0") => Above(radix).ToString(format.Culture) + string.Concat(int.CreateSaturating(power).ToString(CultureInfo.InvariantCulture)
                        .Select(static digit => digit is '-' ? '⁻' : "⁰¹²³⁴⁵⁶⁷⁸⁹"[digit - '0'])),
                    (1d, _) => Option<string>.None,
                    _ => format.Culture.Figure(int.CreateSaturating(power), "+0;-0;0"),
                }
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

    private readonly CalendarSystem _calendar = axis.Calendar.IfNone(CalendarSystem.Iso);
    private readonly Instant _start = axis.Moment(axis.Domain.Low);

    // --- [TICKS]

    internal Seq<Tick> Ticks(float least) {
        ((PeriodUnits Unit, int Count) major, Option<(PeriodUnits Unit, int Count)> minor) = Intervals(least);
        Instant end = axis.Moment(axis.Domain.High);
        Offset[] offsets = [.. axis.Zone.GetZoneIntervals(_start, end + NodaTime.Duration.Epsilon).Select(static interval => interval.WallOffset)];
        (Offset low, Offset high) = (offsets.Min(), offsets.Max());
        return toSeq(minor.ToSeq().Prepend(major)
            .SelectMany((step, rank) => Placed(step, end, low, high).Select(at => new Tick(at, rank is 0)))
            .DistinctBy(static tick => tick.Value)
            .OrderBy(static tick => tick.Value)
            .ToArray());
    }

    private ((PeriodUnits Unit, int Count) Major, Option<(PeriodUnits Unit, int Count)> Minor) Intervals(float least) {
        LocalDateTime low = _start.InZone(axis.Zone, _calendar).LocalDateTime;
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

    private IEnumerable<float> Placed((PeriodUnits Unit, int Count) step, Instant end, Offset least, Offset most) {
        int year = _start.InZone(axis.Zone, _calendar).Year;
        LocalDateTime epoch = step.Unit switch {
            PeriodUnits.Milliseconds => _start.WithOffset(least).LocalDateTime.With(TimeAdjusters.TruncateToSecond),
            PeriodUnits.Seconds or PeriodUnits.Minutes or PeriodUnits.Hours => _start.WithOffset(least).Date.AtMidnight(),
            PeriodUnits.Days => s_epoch,
            PeriodUnits.Weeks => s_epoch.With(DateAdjusters.PreviousOrSame(axis.WeekStart.IfNone(IsoDayOfWeek.Monday))),
            _ => new LocalDate(int.Max(_calendar.MinYear, year - (step.Unit is PeriodUnits.Years ? Euclid.Modulus(year, step.Count) : 0)), 1, 1, _calendar).AtMidnight(),
        };
        return ScaleTicks.Ranks(Math.Ceiling(Elapsed(_start, least) / step.Count), Math.Floor(Elapsed(end, most) / step.Count))
            .Select(rank => epoch.Plus(Stride(step.Unit, (long)rank * step.Count)))
            .Select(axis.Zone.MapLocal)
            .SelectMany<ZoneLocalMapping, ZonedDateTime>(static mapping => mapping.Count switch {
                2 => [mapping.First(), mapping.Last()],
                _ => [Resolvers.LenientResolver(mapping)],
            })
            .Select(static at => at.ToInstant()).Where(moment => moment >= _start && moment <= end).Select(axis.At);

        double Elapsed(Instant at, Offset offset) => Period.Between(epoch, at.WithOffset(offset, epoch.Calendar).LocalDateTime, step.Unit).ToBuilder()[step.Unit];
    }

    private Instant Placing(LocalDateTime local) => local.InZoneLeniently(axis.Zone).ToInstant();

    private static Period Stride(PeriodUnits units, long count) => new PeriodBuilder { [units] = count }.Build();

    // --- [TEXT]

    internal Func<float, string> Written(QuantityFormat format, float least) {
        CultureInfo named = Named(format.Culture);
        string longTime = named.DateTimeFormat.LongTimePattern;
        PeriodUnits units = Intervals(least).Major.Unit;
        LocalDateTimePattern pattern = LocalDateTimePattern.Create(units switch {
            PeriodUnits.Milliseconds => longTime.Contains("ss", StringComparison.Ordinal)
                ? longTime.Replace("ss", "ss.fff", StringComparison.Ordinal) : "HH:mm:ss.fff",
            PeriodUnits.Seconds => longTime,
            PeriodUnits.Minutes or PeriodUnits.Hours => named.DateTimeFormat.ShortTimePattern,
            PeriodUnits.Days or PeriodUnits.Weeks => named.DateTimeFormat.MonthDayPattern,
            PeriodUnits.Months => named.DateTimeFormat.YearMonthPattern,
            _ => "uuuu",
        }, named);
        return value => float.IsFinite(value) ? Label(axis.Moment(axis.Constrained(value)).InZone(axis.Zone, _calendar)) : format.Culture.Figure(value);

        string Label(ZonedDateTime at) {
            string label = pattern.Format(at.LocalDateTime);
            return format.Culture.WithDigits(units is PeriodUnits.Milliseconds or PeriodUnits.Seconds or PeriodUnits.Minutes or PeriodUnits.Hours
                && axis.Zone.MapLocal(at.LocalDateTime).Count is 2 ? string.Create(format.Culture, $"{label} {at.Offset}") : label);
        }
    }

    private CultureInfo Named(CultureInfo culture)
        => Axis.Time.CalendarOf(culture) == _calendar ? culture
            : toSeq(culture.OptionalCalendars).Find(held => Axis.Time.CalendarOf(held) == _calendar).Map(held => {
                CultureInfo named = (CultureInfo)culture.Clone();
                named.DateTimeFormat.Calendar = held;
                return named;
            }).IfNone(culture);
}
