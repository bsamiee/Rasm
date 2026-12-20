using MathNet.Numerics;
using NodaTime;
using NodaTime.Text;
using NodaTime.TimeZones;
using Rasm.Skia.Editing.Quantities;

namespace Rasm.Skia.Plotting;

public closed partial record Axis {
    public sealed record Time : Axis {
        private const double Margin = 2d * 366d * 86_400d;

        private static readonly LocalDateTime s_epoch = new LocalDate(0, 1, 1).AtMidnight();

        private static readonly Seq<(PeriodUnits Unit, int Count)> s_steps =
            from row in Seq<(PeriodUnits Unit, Seq<int> Counts)>(
                (PeriodUnits.Seconds, [1, 5, 15, 30]), (PeriodUnits.Minutes, [1, 5, 15, 30]), (PeriodUnits.Hours, [1, 3, 6, 12]),
                (PeriodUnits.Days, [1, 2]), (PeriodUnits.Weeks, [1]), (PeriodUnits.Months, [1, 3, 6]))
            from count in row.Counts
            select (row.Unit, count);

        private Time(AxisRange domain, Instant origin, DateTimeZone zone) : base(domain) => (Origin, Zone) = (origin, zone);

        public Instant Origin { get; }
        public DateTimeZone Zone { get; }
        public IsoDayOfWeek WeekStart { get; init; } = IsoDayOfWeek.Monday;

        [MethodShape]
        public static Fin<Time> Validated(AxisRange domain, Instant origin, DateTimeZone zone)
            => Fault.Unless(domain.Low - Margin >= (Instant.MinValue - origin).TotalSeconds && domain.High
                + Margin <= (Instant.MaxValue - origin).TotalSeconds, SkiaReason.Range, (domain, origin))
                .Map(_ => new Time(domain, origin, zone));

        public static Func<Reach, Fin<Axis>> Over(Instant origin, DateTimeZone zone) => reach => Validated(reach.Range.IfNone(AxisRange.Unit), origin, zone).Map(static time => (Axis)time);

        public override Option<Axis> WithDomain(AxisRange range) => Validated(range, Origin, Zone).Map(_ => (Axis)(this with { Domain = range })).ToOption();

        public override Seq<(float Value, bool Major)> Ticks(float least) {
            (PeriodUnits Unit, int Count) major = Chosen(least);
            return toSeq(s_steps.TakeWhile(step => step != major).Last.ToSeq().Prepend(major)
                .SelectMany((step, rank) => Placed(step).Map(at => (Value: at, Major: rank is 0)))
                .DistinctBy(static tick => tick.Value)
                .OrderBy(static tick => tick.Value)
                .ToArray());
        }

        internal override Func<float, string> Formatter(QuantityFormat format) {
            if (Notation.IsSome) return base.Formatter(format);
            LocalDateTimePattern pattern = LocalDateTimePattern.Create(Chosen(Resolution).Unit switch {
                PeriodUnits.Seconds => format.Culture.DateTimeFormat.LongTimePattern,
                PeriodUnits.Minutes or PeriodUnits.Hours => format.Culture.DateTimeFormat.ShortTimePattern,
                PeriodUnits.Days or PeriodUnits.Weeks => format.Culture.DateTimeFormat.MonthDayPattern,
                PeriodUnits.Months => format.Culture.DateTimeFormat.YearMonthPattern,
                _ => "uuuu",
            }, format.Culture);
            return value => float.IsFinite(value) ? pattern.Format(Local(Constrained(value))) : value.ToString(format.Culture);
        }

        private (PeriodUnits Unit, int Count) Chosen(float least) {
            LocalDateTime low = Local(Domain.Low);
            Instant start = Placing(low);
            double need = least * MathF.Abs(Domain.Span);
            double Length(PeriodUnits units, int count)
                => units switch {
                    PeriodUnits.Seconds or PeriodUnits.Minutes or PeriodUnits.Hours => Stride(units, count).ToDuration().TotalSeconds,
                    _ => (Placing(low.Plus(Stride(units, count))) - start).TotalSeconds,
                };
            return s_steps.Find(step => Length(step.Unit, step.Count) >= need)
                .IfNone(() => (PeriodUnits.Years, (int)Math.Ceiling(Nice((float)(need / Length(PeriodUnits.Years, 1))).Map(static held => held.Step).IfNone(1d))));
        }

        private Seq<float> Placed((PeriodUnits Unit, int Count) step) {
            LocalDateTime epoch = step.Unit is PeriodUnits.Weeks ? s_epoch.With(DateAdjusters.PreviousOrSame(WeekStart)) : s_epoch;
            (Instant start, Instant end) = (Moment(Domain.Low), Moment(Domain.High));
            Offset[] offsets = [.. Zone.GetZoneIntervals(start, end + NodaTime.Duration.Epsilon).Select(static interval => interval.WallOffset)];
            long Elapsed(Instant at, Offset offset) => Period.Between(epoch, at.WithOffset(offset).LocalDateTime, step.Unit).ToBuilder()[step.Unit];
            (long low, long high) = (Elapsed(start, offsets.Min()), Elapsed(end, offsets.Max()));
            long first = low + Euclid.Modulus(-low, step.Count);
            long last = (high - first) / step.Count;
            return toSeq(Enumerable.Range(0, high >= first && last < Densest ? (int)last + 1 : 0)
                .Select(rank => epoch.Plus(Stride(step.Unit, first + (long)rank * step.Count)))
                .Select(Zone.MapLocal)
                .SelectMany<ZoneLocalMapping, ZonedDateTime>(static mapping => mapping.Count switch {
                    2 => [mapping.First(), mapping.Last()],
                    _ => [Resolvers.LenientResolver(mapping)],
                })
                .Select(at => (float)(at.ToInstant() - Origin).TotalSeconds)
                .Where(Domain.Contains)
                .ToArray());
        }

        private Instant Placing(LocalDateTime local) => local.InZoneLeniently(Zone).ToInstant();

        private Instant Moment(float seconds) => Origin + NodaTime.Duration.FromSeconds(seconds);

        private LocalDateTime Local(float seconds) => Moment(seconds).InZone(Zone).LocalDateTime;

        private static Period Stride(PeriodUnits units, long count) => new PeriodBuilder { [units] = count }.Build();
    }
}
