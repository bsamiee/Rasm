using System.ComponentModel;
using System.Globalization;
using NodaTime;
using NodaTime.Text;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DateField<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlKind Kind { get; init; } = ControlKind.Text;
    public Option<LocalDate> Min { get; init; }
    public Option<LocalDate> Max { get; init; }
    public Option<LocalTime> MinTime { get; init; }
    public Option<LocalTime> MaxTime { get; init; }
    public Option<Factor> Fine { get; init; }
    public Option<string> Pattern { get; init; }

    public override View Build(BuildContext context) {
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        CalendarSystem system = culture.DateTimeFormat.Calendar switch {
            PersianCalendar => CalendarSystem.PersianAstronomical,
            HijriCalendar => CalendarSystem.IslamicBcl,
            UmAlQuraCalendar => CalendarSystem.UmAlQura,
            HebrewCalendar => CalendarSystem.HebrewCivil,
            JulianCalendar => CalendarSystem.Julian,
            _ => CalendarSystem.Iso,
        };
        return Value switch {
            Bound<LocalDate> date => Dated(date, Clock.Dates, Min, Max),
            Bound<LocalTime> time => Dated(time, Clock.Times(cyclic: MinTime.IsNone && MaxTime.IsNone), Clock.Epoch, Clock.Epoch),
            Bound<LocalDateTime> moment => Dated(moment, Clock.Moments, Min, Max),
            Bound<YearMonth> month => Dated(month, Clock.Months, Min, Max),
            Bound<DateInterval> interval => Interval(interval),
            _ => new Readout<T>(Value),
        };

        static Option<LocalDate> In(Option<LocalDate> day, CalendarSystem calendar) => day.Bind(held => Clock.InCalendar(held, calendar).ToOption());

        View Dated<TDate>(Bound<TDate> bound, Clock<TDate> clock, Option<LocalDate> first, Option<LocalDate> last) where TDate : notnull, IComparable<TDate> {
            TDate seed = (bound.Value || bound.Reference || bound.Default).IfNone(clock.At(Clock.Epoch, LocalTime.Midnight));
            LocalDate day = clock.Days.Map(days => days.Get(seed)).IfNone(Clock.Epoch);
            CalendarSystem calendar = !clock.ByMonth && day.Cons(first.ToSeq() + last.ToSeq()).ForAll(date => Clock.InCalendar(date, system).IsSucc) ? system : day.Calendar;
            Bound<TDate> shown = clock.Days.Filter(_ => !clock.ByMonth).Map(days => bound.Focused(held => clock.In(held, calendar).ToOption(),
                (held, next) => clock.In(next, days.Get(held).Calendar), restored: bound.Restored)).IfNone(bound);
            return new DateEditor<TDate>(shown, clock, clock.In(seed, calendar).IfFail(seed),
                In(first, calendar).Map(date => clock.At(date, MinTime.IfNone(LocalTime.Midnight))),
                In(last, calendar).Map(date => clock.At(date, MaxTime.IfNone(LocalTime.MaxValue))), calendar, context).Drawn(Kind, Fine, Pattern);
        }

        View Interval(Bound<DateInterval> interval) {
            CalendarSystem calendar = (interval.Value || interval.Reference || interval.Default).Map(static held => held.Start.Calendar).IfNone(system);
            Option<LocalDate> min = In(Min, calendar);
            Option<LocalDate> max = In(Max, calendar);
            return (new Flex(PhysicalAxis.Horizontal,
                Dated(Endpoint(start: true), Clock.Dates, min, interval.Value.Map(held => max.Fold(held.End, LocalDate.Min)) || max),
                CommandAppearance.Chevron(UnitPoint.Trailing),
                Dated(Endpoint(start: false), Clock.Dates, interval.Value.Map(held => min.Fold(held.Start, LocalDate.Max)) || min, max)) {
                Align = UnitPoint.Center,
                Width = Sizing.Fill,
            }).Showing(interval);

            Bound<LocalDate> Endpoint(bool start) => interval.Focused(
                held => Some(start ? held.Start : held.End), (held, day) => {
                    (LocalDate from, LocalDate to) = start ? (day, held.End) : (held.Start, day);
                    return from <= to ? new DateInterval(from, to) : Fault.Of(SkiaReason.Order, (from, to));
                }) with { Key = new Key.Named(start ? nameof(DateInterval.Start) : nameof(DateInterval.End)).Under(interval.Key) };
        }
    }
}

[Description("One date a person types, scrubs or picks, held in the calendar it is shown in")]
file sealed record DateEditor<TDate>(Bound<TDate> Value, Clock<TDate> Clock, TDate Held, Option<TDate> Low, Option<TDate> High, CalendarSystem Calendar, BuildContext Context)
    where TDate : notnull, IComparable<TDate> {
    private CultureInfo Culture { get; } = Value.Formatted(Context.Format).Culture;

    internal View Drawn(ControlKind kind, Option<Factor> fine, Option<string> stated) {
        IPattern<TDate> pattern = Clock.Pattern(stated, Culture, Held);
        TextField entry = TextField.Projected(Value, Displayed, (held, typed) => Clock.Pattern(stated, Culture, held.IfNone(Held)).Parse(QuantityFormat.DecimalDigits(typed)) switch {
            { Success: true } parsed => Clock.In(parsed.Value, Calendar).Bind<TDate>(value => Fits(value) ? value : Fault.Of(SkiaReason.Range, typed)),
            var failed => Fault.Of(SkiaReason.Unreadable, typed, inner: Error.New(failed.Exception)),
        });
        return kind == ControlKind.Scrub ? Scrub() : entry with {
            Opens = Clock.Days.Filter(_ => Clock.ByMonth || Value.Value.IsSome).Map(days => new FieldList(() => Clock.ByMonth ? Months(days) : Days(days))),
        };

        string Displayed(TDate held) => Culture.WithDigits(pattern.Format(held));

        Option<TDate> End(TDate held, int sign) => (sign < 0 ? Low : High).Filter(Fits) || Bounded(Clock.Positioned(held, sign < 0 ? 0d : 1d, StepSize.Normal));

        Option<TDate> Placed(TDate held, double share, StepSize size) => Bounded(Clock.Positioned(held, double.Clamp(share, 0d, 1d), size));

        View Scrub() => FieldGrips.Scrubbed(
            new Interaction.Drag<TDate>(Value, Grips.Of<TDate>(
                held => Grips.Numbered([UnitPoint.Center.Vector with { X = (float)Clock.Share(held) }]),
                (held, grip, modifiers) => Placed(held, grip.At.X, modifiers.StepSize)) with {
                Adjusted = Some((TDate held, Key _, Adjustment change) => change switch {
                    Adjustment.Step step => Try.lift(() => Clock.Shifted(held, step.Count, step.StepSize)).Run().Match(Succ: Bounded, Fail: _ => End(held, step.Count)),
                    Adjustment.End end => End(held, end.Sign),
                    Adjustment.Number number => Placed(held, number.Value, StepSize.Normal),
                }),
            }) {
                Fine = fine,
            }.Speaking(_ => Value.Value.Map(Displayed)), entry).Stretched(PhysicalAxis.Horizontal).Showing(Value);
    }

    // --- [LIMITS]

    private bool Fits(TDate candidate) => Low.ForAll(low => candidate.CompareTo(low) >= 0) && High.ForAll(high => candidate.CompareTo(high) <= 0);

    private Option<TDate> Bounded(TDate candidate)
        => (Low.Exists(low => candidate.CompareTo(low) < 0) ? Low : High.Exists(high => candidate.CompareTo(high) > 0) ? High : Some(candidate)).Filter(Fits);

    // --- [PICKING]

    private static Key.Named DayKey(LocalDate date) => new(LocalDatePattern.Iso.Format(date));

    private string Titled(LocalDate day) => Culture.WithDigits(YearMonthPattern.Create("G", Culture, day.ToYearMonth()).Format(day.ToYearMonth()));

    private View Turn(Lens<TDate, LocalDate> days, int sign, bool year) {
        string key = (sign < 0, year) switch {
            (true, true) => "Date.PreviousYear",
            (true, false) => "Date.PreviousMonth",
            (false, true) => "Date.NextYear",
            (false, false) => "Date.NextMonth",
        };
        Option<TDate> destination = Turned(Held);
        View chevron = CommandAppearance.Chevron(sign < 0 ? UnitPoint.Leading : UnitPoint.Trailing);
        return Buttons.Pressable([year && !Clock.ByMonth ? new View.Flex(PhysicalAxis.Horizontal, chevron, chevron) { Align = UnitPoint.Center } : chevron],
            destination.Map<Interaction>(_ => new Interaction.Press(_ => Value.Edited(new Edit<TDate>(EditPhase.Commit, current => Turned(current).IfNone(current))))),
            new AccessibilityProperties { Label = Readout.Words.Write(Culture, key, ("period", destination.Map(held => Titled(days.Get(held))).IfNone("none"))) }) with {
            Key = new Key.Named(key).Under(Value.Key),
        };

        Option<TDate> Turned(TDate current) {
            LocalDate day = days.Get(current);
            return Try.lift(() => year ? day.PlusYears(sign) : day.PlusMonths(sign)).Run().ToOption()
                .Map(next => High.Map(days.Get).Fold(Low.Map(days.Get).Fold(next, LocalDate.Max), LocalDate.Min))
                .Filter(next => int.Sign(year ? next.Year.CompareTo(day.Year) : next.ToYearMonth().CompareTo(day.ToYearMonth())) == sign)
                .Bind(next => Bounded(days.Set(next, current)));
        }
    }

    private View.Flex Months(Lens<TDate, LocalDate> days) {
        LocalDate shown = days.Get(Held);
        YearMonthPattern label = YearMonthPattern.Create("MMMM", Culture, shown.ToYearMonth());
        return new(PhysicalAxis.Vertical,
            new View.Flex(PhysicalAxis.Horizontal, Turn(days, -1, year: true), new View.Text(Culture.Figure(shown.Year)) { Role = TypeRole.Title }.Stretched(PhysicalAxis.Horizontal),
                Turn(days, 1, year: true)) { Align = UnitPoint.Center },
            Choices<TDate>.Of(Value, toSeq(Range(1, Calendar.GetMonthsInYear(shown.Year))).Map(slot => days.Set(new LocalDate(shown.Year, slot, 1, Calendar), Held)).Filter(Fits),
                held => new Item<TDate>(label.Format(days.Get(held).ToYearMonth())), Culture, Some<Func<TDate, Key>>(held => DayKey(days.Get(held))))
                .Picking(Search.Everything, Value.Value, chosen => Value.Write(EditPhase.Commit, chosen))) { Gap = Gap.Row };
    }

    private View.Flex Days(Lens<TDate, LocalDate> days) {
        LocalDate shown = days.Get(Held);
        DateInterval span = shown.ToYearMonth().ToDateInterval();
        DayOfWeek first = Culture.DateTimeFormat.FirstDayOfWeek;
        int leading = (span.Start.DayOfWeek.ToDayOfWeek() - first + NodaConstants.DaysPerWeek) % NodaConstants.DaysPerWeek;
        int weeks = (leading + span.Length - 1) / NodaConstants.DaysPerWeek + 1;
        Seq<int> weekdays = toSeq(Range(0, NodaConstants.DaysPerWeek)).Strict();
        LocalDatePattern spoken = LocalDatePattern.Create("D", Culture).WithCalendar(shown.Calendar);
        Seq<Option<LocalDate>> cells = toSeq(Enumerable.Range(-leading, weeks * NodaConstants.DaysPerWeek))
            .Map(offset => Try.lift(() => span.Start.PlusDays(offset)).Run().ToOption()).Strict();
        Seq<(Key Key, LocalDate Date)> offered = cells.Somes().Filter(day => Low.ForAll(low => day >= days.Get(low)) && High.ForAll(high => day <= days.Get(high)))
            .Map(static day => ((Key)DayKey(day), day)).Strict();
        HashMap<Key, LocalDate> byKey = toHashMap(offered);
        Interaction.Choose choose = new(offered.Map(static day => day.Key), Keyed.Chosen(Value, current => Some<Key>(DayKey(days.Get(current))),
            (current, key) => byKey.Find(key).Bind(date => Bounded(days.Set(date, current))))) { Picks = true };
        Seq<View> headers = weekdays.Map(offset => (View)new View.Text(Culture.DateTimeFormat.GetAbbreviatedDayName((DayOfWeek)(((int)first + offset) % NodaConstants.DaysPerWeek))) {
            Role = TypeRole.Note,
            Accessibility = new() {
                Role = AccessibilityRole.GridCell,
                Grid = new AccessibilityGrid { RowIndex = 0, ColumnIndex = offset, IsHeader = true },
            },
        });
        return new(PhysicalAxis.Vertical,
            new View.Flex(PhysicalAxis.Horizontal, Turn(days, -1, year: true), Turn(days, -1, year: false),
                new View.Text(Titled(shown)) { Role = TypeRole.Title, Width = Sizing.Fill }, Turn(days, 1, year: false), Turn(days, 1, year: true)) {
                Align = UnitPoint.Center,
            },
            choose.Drawn(member => new View.Grid(new Tracks(weekdays.Map(static _ => Sizing.Fill)),
                headers.Cons(toSeq(Range(0, weeks)).Map(row => weekdays.Map(column => cells[row * NodaConstants.DaysPerWeek + column]
                    .Map(day => Cell(member, day, row, column)).IfNone(static () => new View.Layers()))))) {
                Key = new Key.Named(nameof(Days)).Under(Value.Key),
                Accessibility = new() {
                    Role = AccessibilityRole.Grid,
                    Label = Value.Name,
                    Grid = new AccessibilityGrid { RowCount = weeks + 1, ColumnCount = NodaConstants.DaysPerWeek },
                },
            })) {
            Gap = Gap.Row,
        };

        View Cell(Func<View, Key, View> member, LocalDate date, int row, int column) {
            Key key = DayKey(date);
            bool selectable = byKey.ContainsKey(key);
            View cell = new View.Text(Culture.Figure(date.Day)) {
                Key = key,
                Role = TypeRole.Body,
                Style = new(StyleRole.Cell) {
                    States = (date == shown ? [StyleState.Chosen] : HashSet<StyleState>())
                        .Union(date.Month == shown.Month ? [] : [StyleState.Muted])
                        .Union(selectable ? [] : [StyleState.Disabled]),
                },
                Accessibility = new() {
                    Role = AccessibilityRole.GridCell,
                    Label = Culture.WithDigits(spoken.Format(date)),
                    Grid = new AccessibilityGrid { RowIndex = row + 1, ColumnIndex = column },
                },
            };
            return selectable ? member(cell, key) : cell;
        }
    }
}

[Description("How one kind of date is made of a day and a time, written, scrubbed through its month or day, and stepped")]
file sealed record Clock<TDate>(
    Func<LocalDate, LocalTime, TDate> At,
    Seq<string> Formats,
    Func<string, CultureInfo, TDate, IPattern<TDate>> Written,
    Func<TDate, double> Share,
    Func<TDate, double, StepSize, TDate> Positioned,
    Func<TDate, int, StepSize, TDate> Shifted) where TDate : notnull {
    internal Option<Lens<TDate, LocalDate>> Days { get; init; }
    [Description("Whether a person picks a month of a year, which stays in the calendar of the value")]
    internal bool ByMonth { get; init; }
    [Description("Patterns read after the formats of the culture. One writes a value those formats would cut short")]
    internal Func<TDate, Seq<(IPattern<TDate> Pattern, Func<TDate, bool> Writes)>> Exact { get; init; } = static _ => [];

    internal IPattern<TDate> Pattern(Option<string> stated, CultureInfo culture, TDate basis) {
        CompositePatternBuilder<TDate> patterns = new() { { Written(stated.IfNone(Formats[0]), culture, basis), static _ => true } };
        Formats.Iter(format => patterns.Add(Written(format, culture, basis), static _ => false));
        Exact(basis).Iter(exact => patterns.Add(exact.Pattern, held => stated.IsNone && exact.Writes(held)));
        return patterns.Build();
    }

    internal Fin<TDate> In(TDate held, CalendarSystem calendar)
        => Days.Map(days => Clock.InCalendar(days.Get(held), calendar).Map(day => days.Set(day, held))).IfNone(held);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Clock {
    internal static LocalDate Epoch { get; } = new(2000, 1, 1);

    internal static Clock<LocalDate> Dates { get; } = new(
        static (day, _) => day,
        ["d", "D"], LocalDatePattern.Create,
        static held => (double)(held.Day - 1) / (Slots(held) - 1),
        static (held, share, size) => {
            int stride = size == StepSize.Coarse ? NodaConstants.DaysPerWeek : 1;
            int last = Slots(held) - 1;
            int slot = (int)double.Min(Slot(share, (double)last / stride) * stride, last);
            return new LocalDate(held.Year, held.Month, slot + 1, held.Calendar);
        },
        static (held, units, size) => size == StepSize.Coarse ? held.PlusMonths(units) : held.PlusDays(units)) {
        Days = Some(Lens.identity<LocalDate>()),
        Exact = static _ => [(LocalDatePattern.Iso, static _ => false)],
    };

    internal static Clock<LocalDateTime> Moments { get; } = new(
        static (day, time) => day.At(time),
        ["G", "g"], LocalDateTimePattern.Create,
        static held => ((held.Day - 1) * NodaConstants.HoursPerDay + (double)held.Hour) / (Slots(held.Date) * NodaConstants.HoursPerDay - 1),
        static (held, share, size) => {
            int days = Slots(held.Date);
            double hour = share * (days * NodaConstants.HoursPerDay - 1d);
            return size == StepSize.Fine
                ? held.PlusHours((long)double.Round(hour, MidpointRounding.ToEven) - (held.Day - 1L) * NodaConstants.HoursPerDay - held.Hour)
                : Dates.Positioned(held.Date, double.Clamp((hour - held.Hour) / ((days - 1d) * NodaConstants.HoursPerDay), 0d, 1d), size).At(held.TimeOfDay);
        },
        static (held, units, size) => size == StepSize.Fine ? held.PlusHours(units)
            : size == StepSize.Coarse ? held.PlusMonths(units) : held.PlusDays(units)) {
        Days = Some(Lens<LocalDateTime, LocalDate>.New(static held => held.Date, static day => held => day + held.TimeOfDay)),
        Exact = static _ => [
            (LocalDateTimePattern.VariablePrecisionIso, static _ => false),
            (LocalDateTimePattern.CreateWithInvariantCulture("uuuu'-'MM'-'dd' 'HH':'mm':'ss"), static _ => false),
            (LocalDateTimePattern.CreateWithInvariantCulture("uuuu'-'MM'-'dd' 'HH':'mm"), static _ => false),
            (LocalDateTimePattern.FullRoundtrip, static held => held.Calendar != CalendarSystem.Iso && held.NanosecondOfSecond is not 0),
            (LocalDateTimePattern.ExtendedIso, static held => held.Calendar == CalendarSystem.Iso && held.NanosecondOfSecond is not 0),
        ],
    };

    internal static Clock<YearMonth> Months { get; } = new(
        static (day, _) => day.ToYearMonth(),
        ["G"], YearMonthPattern.Create,
        static held => (double)(held.Month - 1) / (held.Calendar.GetMonthsInYear(held.Year) - 1),
        static (held, share, _) => new YearMonth(held.Year, (int)Slot(share, held.Calendar.GetMonthsInYear(held.Year) - 1) + 1, held.Calendar),
        static (held, units, size) => size == StepSize.Coarse ? held.OnDayOfMonth(1).PlusYears(units).ToYearMonth() : held.PlusMonths(units)) {
        Days = Some(Lens<YearMonth, LocalDate>.New(static held => held.OnDayOfMonth(1), static day => _ => day.ToYearMonth())),
        ByMonth = true,
        Exact = static basis => [(YearMonthPattern.Iso.WithTemplateValue(basis), static _ => false)],
    };

    internal static Clock<LocalTime> Times(bool cyclic) {
        long last = LocalTime.MaxValue.NanosecondOfDay;
        static long Unit(StepSize size) => size == StepSize.Fine ? NodaConstants.NanosecondsPerSecond
            : size == StepSize.Coarse ? NodaConstants.NanosecondsPerHour : NodaConstants.NanosecondsPerMinute;
        return new(static (_, time) => time, ["T", "t"], LocalTimePattern.Create,
            held => (double)held.NanosecondOfDay / last,
            (_, share, size) => LocalTime.FromNanosecondsSinceMidnight((long)Slot(share, last / Unit(size)) * Unit(size)),
            (held, units, size) => cyclic
                ? held.PlusNanoseconds(units % (NodaConstants.NanosecondsPerDay / Unit(size)) * Unit(size))
                : LocalTime.FromNanosecondsSinceMidnight((long)double.Clamp(held.NanosecondOfDay + units * (double)Unit(size), 0d, last))) {
            Exact = static _ => [(LocalTimePattern.VariablePrecisionIso, static held => held.NanosecondOfSecond is not 0)],
        };
    }

    internal static Fin<LocalDate> InCalendar(LocalDate day, CalendarSystem calendar)
        => day.Calendar == calendar ? day : Try.lift(() => day.WithCalendar(calendar)).Run()
            .MapFail(error => Fault.Of(SkiaReason.Range, day, inner: error));

    private static int Slots(LocalDate date) => date.Calendar.GetDaysInMonth(date.Year, date.Month);

    private static double Slot(double share, double last) => double.Round(share * last, MidpointRounding.ToEven);
}
