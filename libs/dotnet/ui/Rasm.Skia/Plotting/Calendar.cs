using System.Collections.Generic;
using NodaTime;
using NodaTime.Text;
using NodaTime.TimeZones;
using Rasm.Skia.Editing.Quantities;

namespace Rasm.Skia.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial record Axis {
    public sealed record Time : Axis {
        private static readonly LocalDateTime s_epoch = new LocalDate(0, 1, 1).AtMidnight();
        private static readonly double s_margin = NodaTime.Duration.FromDays(2 * 366).TotalSeconds;

        private static readonly Seq<(PeriodUnits Unit, int Count)> s_steps =
            from row in Seq<(PeriodUnits Unit, Seq<int> Counts)>(
                (PeriodUnits.Milliseconds, [1, 2, 5, 10, 20, 50, 100, 200, 500]),
                (PeriodUnits.Seconds, [1, 5, 15, 30]), (PeriodUnits.Minutes, [1, 5, 15, 30]), (PeriodUnits.Hours, [1, 3, 6, 12]),
                (PeriodUnits.Days, [1, 2]), (PeriodUnits.Weeks, [1]), (PeriodUnits.Months, [1, 3, 6]))
            from count in row.Counts
            select (row.Unit, count);

        public Instant Origin { get; }
        public DateTimeZone Zone { get; }
        public IsoDayOfWeek WeekStart { get; init; } = IsoDayOfWeek.Monday;

        private Time(AxisRange domain, Instant origin, DateTimeZone zone) : base(domain) => (Origin, Zone) = (origin, zone);

        [MethodShape]
        public static Fin<Time> Validated(AxisRange domain, Instant origin, DateTimeZone zone)
            => Fault.Unless(domain.Low - s_margin >= (Instant.MinValue - origin).TotalSeconds && domain.High
                + s_margin <= (Instant.MaxValue - origin).TotalSeconds, SkiaReason.Range, (domain, origin))
                .Map(_ => new Time(domain, origin, zone));

        public static Func<Reach, Fin<Axis>> Over(Instant origin, DateTimeZone zone) => reach => Validated(reach.Range.IfNone(AxisRange.Unit), origin, zone).Map(static time => (Axis)time);

        public override Option<Axis> WithDomain(AxisRange range) => Validated(range, Origin, Zone).Map(_ => (Axis)(this with { Domain = range })).ToOption();

        public override Seq<(float Value, bool Major)> Ticks(float least) {
            ((PeriodUnits Unit, int Count) major, Option<(PeriodUnits Unit, int Count)> minor) = Intervals(least);
            return toSeq(minor.ToSeq().Prepend(major)
                .SelectMany((step, rank) => Placed(step).Map(at => (Value: at, Major: rank is 0)))
                .DistinctBy(static tick => tick.Value)
                .OrderBy(static tick => tick.Value)
                .ToArray());
        }

        internal override Func<float, string> Formatter(QuantityFormat format, float least = Resolution) {
            return Notation.IsSome ? base.Formatter(format, least) : LocalFormat();

            Func<float, string> LocalFormat() {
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
                return value => float.IsFinite(value) ? Label(Moment(Constrained(value)).InZone(Zone)) : value.ToString(format.Culture);

                string Label(ZonedDateTime at) {
                    string label = pattern.Format(at.LocalDateTime);
                    return units is PeriodUnits.Milliseconds or PeriodUnits.Seconds or PeriodUnits.Minutes or PeriodUnits.Hours
                        && Zone.MapLocal(at.LocalDateTime).Count is 2 ? string.Create(format.Culture, $"{label} {at.Offset}") : label;
                }
            }
        }

        private ((PeriodUnits Unit, int Count) Major, Option<(PeriodUnits Unit, int Count)> Minor) Intervals(float least) {
            LocalDateTime low = Local(Domain.Low);
            Instant start = Placing(low);
            double need = double.Max(MinimumShare(least) * Math.Abs(Domain.Span), Quantum);
            double Length(PeriodUnits units, int count) => units switch {
                PeriodUnits.Milliseconds or PeriodUnits.Seconds or PeriodUnits.Minutes or PeriodUnits.Hours => Stride(units, count).ToDuration().TotalSeconds,
                _ => (Placing(low.Plus(Stride(units, count))) - start).TotalSeconds,
            };
            int first = s_steps.TakeWhile(step => Length(step.Unit, step.Count) < need).Count;
            return first < s_steps.Count
                ? (s_steps[first], s_steps.Take(first).Last)
                : Nice(need / Length(PeriodUnits.Years, 1)).Match(
                    Some: step => ((PeriodUnits.Years, int.Max(1, int.CreateSaturating(Math.Ceiling(step.Step)))),
                        step.Step > 1d ? Some((PeriodUnits.Years, int.Max(1, int.CreateSaturating(step.Step / step.Divisions)))) : s_steps.Last),
                    None: () => ((PeriodUnits.Years, 1), s_steps.Last));
        }

        private Seq<float> Placed((PeriodUnits Unit, int Count) step) {
            (Instant start, Instant end) = (Moment(Domain.Low), Moment(Domain.High));
            return toSeq((step.Unit is PeriodUnits.Milliseconds ? Subsecond() : WallClock())
                .Where(moment => moment >= start && moment <= end).Select(moment => (float)(moment - Origin).TotalSeconds));

            IEnumerable<long> Offsets(long low, long high)
                => Lattice(Math.Ceiling((double)low / step.Count), Math.Floor((double)high / step.Count)).Select(rank => (long)rank * step.Count);

            IEnumerable<Instant> Subsecond() {
                Instant anchor = Instant.FromUnixTimeSeconds(start.ToUnixTimeSeconds());
                (long low, long high) = ((long)Math.Floor((start - anchor).TotalMilliseconds), (long)Math.Ceiling((end - anchor).TotalMilliseconds));
                return Offsets(low, high).Select(milliseconds => anchor + NodaTime.Duration.FromMilliseconds(milliseconds));
            }

            IEnumerable<Instant> WallClock() {
                Offset[] offsets = [.. Zone.GetZoneIntervals(start, end + NodaTime.Duration.Epsilon).Select(static interval => interval.WallOffset)];
                (Offset minOffset, Offset maxOffset) = (offsets.Min(), offsets.Max());
                LocalDateTime epoch = step.Unit switch {
                    PeriodUnits.Seconds or PeriodUnits.Minutes or PeriodUnits.Hours => start.WithOffset(minOffset).Date.AtMidnight(),
                    PeriodUnits.Weeks => s_epoch.With(DateAdjusters.PreviousOrSame(WeekStart)),
                    _ => s_epoch,
                };
                long Elapsed(Instant at, Offset offset) => Period.Between(epoch, at.WithOffset(offset).LocalDateTime, step.Unit).ToBuilder()[step.Unit];
                return Offsets(Elapsed(start, minOffset), Elapsed(end, maxOffset))
                    .Select(count => epoch.Plus(Stride(step.Unit, count)))
                    .Select(Zone.MapLocal)
                    .SelectMany<ZoneLocalMapping, ZonedDateTime>(static mapping => mapping.Count switch {
                        2 => [mapping.First(), mapping.Last()],
                        _ => [Resolvers.LenientResolver(mapping)],
                    })
                    .Select(static at => at.ToInstant());
            }
        }

        private Instant Placing(LocalDateTime local) => local.InZoneLeniently(Zone).ToInstant();

        private Instant Moment(float seconds) => Origin + NodaTime.Duration.FromSeconds(seconds);

        private LocalDateTime Local(float seconds) => Moment(seconds).InZone(Zone).LocalDateTime;

        private static Period Stride(PeriodUnits units, long count) => new PeriodBuilder { [units] = count }.Build();
    }
}
