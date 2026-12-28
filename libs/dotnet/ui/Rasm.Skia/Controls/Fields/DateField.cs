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
        CalendarSystem Calendar(LocalDate day, Option<LocalDate> low, Option<LocalDate> high)
            => day.Cons(low.ToSeq() + high.ToSeq()).ForAll(date => Clock.InCalendar(date, system).IsSucc) ? system : day.Calendar;

        static Option<LocalDate> In(Option<LocalDate> day, CalendarSystem calendar)
            => day.Bind(held => Clock.InCalendar(held, calendar).ToOption());

        return Value switch {
            Bound<LocalDate> date => Daily(date, Min, Max),
            Bound<LocalTime> time => Clock.Times(MinTime.IsNone && MaxTime.IsNone).Dated(time, Kind, Fine,
                basis => new CompositePatternBuilder<LocalTime> {
                    { LocalTimePattern.Create(Pattern.IfNone("T"), culture, basis), static _ => true },
                    { LocalTimePattern.Create("T", culture, basis), static _ => false },
                    { LocalTimePattern.Create("t", culture, basis), static _ => false },
                    { LocalTimePattern.VariablePrecisionIso, held => Pattern.IsNone && held.NanosecondOfSecond is not 0 },
                }.Build(), MinTime || Some(LocalTime.Midnight), MaxTime || Some(LocalTime.MaxValue), LocalTime.Midnight, context),
            Bound<LocalDateTime> moment => Timed(moment),
            Bound<YearMonth> month => Monthly(month),
            Bound<DateInterval> interval => Interval(interval),
            _ => new Readout<T>(Value),
        };

        View Daily(Bound<LocalDate> date, Option<LocalDate> lower, Option<LocalDate> upper) {
            LocalDate seed = (date.Value || date.Reference || date.Default).IfNone(Clock.Epoch);
            CalendarSystem calendar = Calendar(seed, lower, upper);
            Bound<LocalDate> projected = date.Focused(held => Clock.InCalendar(held, calendar).ToOption(),
                static (held, day) => Clock.InCalendar(day, held.Calendar), restored: date.Restored);
            return Clock.Dates.Dated(projected, Kind, Fine, basis => new CompositePatternBuilder<LocalDate> {
                { LocalDatePattern.Create(Pattern.IfNone("d"), culture, basis), static _ => true },
                { LocalDatePattern.Create("d", culture, basis), static _ => false },
                { LocalDatePattern.Create("D", culture, basis), static _ => false },
                { LocalDatePattern.Iso, static _ => false },
            }.Build(), In(lower, calendar), In(upper, calendar),
                Clock.InCalendar(seed, calendar).IfFail(seed), context, day => Clock.InCalendar(day, calendar));
        }

        View Timed(Bound<LocalDateTime> moment) {
            LocalDateTime seed = (moment.Value || moment.Reference || moment.Default).IfNone(Clock.Epoch.AtMidnight());
            CalendarSystem calendar = Calendar(seed.Date, Min, Max);
            static Fin<LocalDateTime> InCalendar(LocalDateTime held, CalendarSystem to)
                => Try.lift(() => held.WithCalendar(to)).Run().MapFail(error => Fault.Of(SkiaReason.Range, held, inner: error));
            Bound<LocalDateTime> projected = moment.Focused(held => InCalendar(held, calendar).ToOption(),
                (held, next) => InCalendar(next, held.Calendar), restored: moment.Restored);
            return Clock.Moments.Dated(projected, Kind, Fine, basis => new CompositePatternBuilder<LocalDateTime> {
                { LocalDateTimePattern.Create(Pattern.IfNone("G"), culture, basis), static _ => true },
                { LocalDateTimePattern.Create("G", culture, basis), static _ => false },
                { LocalDateTimePattern.Create("g", culture, basis), static _ => false },
                { LocalDateTimePattern.VariablePrecisionIso, static _ => false },
                { LocalDateTimePattern.CreateWithInvariantCulture("uuuu'-'MM'-'dd' 'HH':'mm':'ss"), static _ => false },
                { LocalDateTimePattern.CreateWithInvariantCulture("uuuu'-'MM'-'dd' 'HH':'mm"), static _ => false },
                { LocalDateTimePattern.FullRoundtrip, held => Pattern.IsNone && calendar != CalendarSystem.Iso && held.NanosecondOfSecond is not 0 },
                { LocalDateTimePattern.ExtendedIso, held => Pattern.IsNone && calendar == CalendarSystem.Iso && held.NanosecondOfSecond is not 0 },
            }.Build(), In(Min, calendar).Map(day => day.At(MinTime.IfNone(LocalTime.Midnight))),
                In(Max, calendar).Map(day => day.At(MaxTime.IfNone(LocalTime.MaxValue))),
                InCalendar(seed, calendar).IfFail(seed), context, held => InCalendar(held, calendar));
        }

        View Monthly(Bound<YearMonth> month) {
            YearMonth seed = (month.Value || month.Reference || month.Default).IfNone(Clock.Epoch.ToYearMonth());
            CalendarSystem calendar = seed.Calendar;
            Option<YearMonth> low = In(Min, calendar).Map(static day => day.ToYearMonth());
            Option<YearMonth> high = In(Max, calendar).Map(static day => day.ToYearMonth());
            View drawn = Clock.Months.Dated(month, Kind, Fine, basis => new CompositePatternBuilder<YearMonth> {
                { YearMonthPattern.Create(Pattern.IfNone("G"), culture, basis), static _ => true },
                { YearMonthPattern.Iso.WithTemplateValue(basis), static _ => false },
            }.Build(), low, high, seed, context,
                held => Clock.InCalendar(held.OnDayOfMonth(1), calendar).Map(static day => day.ToYearMonth()));
            return drawn is TextField entry ? entry with { Opens = new FieldList(() => Months(month.Value.IfNone(seed))) } : drawn;

            View Months(YearMonth shown) {
                YearMonthPattern labels = YearMonthPattern.Create("MMMM", culture, shown);
                YearMonthPattern heading = YearMonthPattern.Create("G", culture, shown);
                return new Flex(PhysicalAxis.Vertical,
                    new Flex(PhysicalAxis.Horizontal,
                        Year(-1), new Text(culture.Figure(shown.Year)) { Role = TypeRole.Title }.Stretched(PhysicalAxis.Horizontal), Year(1)) { Align = UnitPoint.Center },
                    Choices<YearMonth>.Of(month, toSeq(Range(1, calendar.GetMonthsInYear(shown.Year))).Map(slot => new YearMonth(shown.Year, slot, calendar)).Filter(Fits),
                        held => new Item<YearMonth>(labels.Format(held)), culture, Some<Func<YearMonth, Key>>(held => new Key.Named(YearMonthPattern.Iso.Format(held))))
                        .Picking(Search.Everything, month.Value, chosen => month.Write(EditPhase.Commit, chosen))) { Gap = Gap.Row };

                bool Fits(YearMonth value) => low.ForAll(first => value >= first) && high.ForAll(last => value <= last);

                Option<YearMonth> Destination(YearMonth current, int sign)
                    => Try.lift(() => Clock.Months.Shifted(current, sign, StepSize.Coarse)).Run().ToOption()
                        .Map(held => low.Fold(held, static (value, first) => value < first ? first : value))
                        .Map(held => high.Fold(held, static (value, last) => value > last ? last : value))
                        .Filter(held => Fits(held) && int.Sign(held.Year.CompareTo(current.Year)) == sign);

                View Year(int sign) => Clock.Navigation(month, shown, sign, year: true, context,
                    current => Destination(current, sign), heading.Format, doubleChevron: false);
            }
        }

        View Interval(Bound<DateInterval> interval) {
            CalendarSystem calendar = (interval.Value || interval.Reference || interval.Default).Map(static held => held.Start.Calendar).IfNone(system);
            Option<LocalDate> min = In(Min, calendar);
            Option<LocalDate> max = In(Max, calendar);
            return (new Flex(PhysicalAxis.Horizontal,
                Daily(Endpoint(start: true), min, interval.Value.Map(held => max.Fold(held.End, LocalDate.Min)) || max),
                FieldGrips.Chevron(context.RightToLeft),
                Daily(Endpoint(start: false), interval.Value.Map(held => min.Fold(held.Start, LocalDate.Max)) || min, max)) {
                Align = UnitPoint.Center,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            }).Showing(interval);

            Bound<LocalDate> Endpoint(bool start) => interval.Focused(
                held => Some(start ? held.Start : held.End), (held, day) => {
                    (LocalDate from, LocalDate to) = start ? (day, held.End) : (held.Start, day);
                    return from <= to ? new DateInterval(from, to) : Fault.Of(SkiaReason.Order, (from, to));
                }) with { Key = new Key.Named(start ? nameof(DateInterval.Start) : nameof(DateInterval.End)).Under(interval.Key) };
        }
    }
}

file sealed record Clock<TDate>(
    Func<TDate, double> Share,
    Func<TDate, double, StepSize, TDate> Positioned,
    Func<TDate, int, StepSize, TDate> Shifted) where TDate : notnull, IComparable<TDate> {
    internal Option<Lens<TDate, LocalDate>> Days { get; init; }

    internal View Dated(Bound<TDate> bound, ControlKind kind, Option<Factor> fine, Func<TDate, IPattern<TDate>> patterns,
        Option<TDate> min, Option<TDate> max, TDate seed, BuildContext context, Func<TDate, Fin<TDate>>? normalize = null) {
        Option<LocalDate> minDay = from days in Days from low in min select days.Get(low);
        Option<LocalDate> maxDay = from days in Days from high in max select days.Get(high);
        IPattern<TDate> pattern = patterns((bound.Value || bound.Reference || bound.Default).IfNone(seed));
        string Display(TDate held) => context.Format.Culture.WithDigits(pattern.Format(held));
        TextField entry = TextField.Projected(bound, Display, (held, typed) => patterns(held.IfNone(seed)).Parse(QuantityFormat.DecimalDigits(typed)) switch {
            { Success: true } parsed => (normalize?.Invoke(parsed.Value) ?? parsed.Value)
                .Bind<TDate>(value => Fits(value) ? value : Fault.Of(SkiaReason.Range, typed)),
            var failed => Fault.Of(SkiaReason.Unreadable, typed, inner: Error.New(failed.Exception)),
        });
        return kind == ControlKind.Scrub ? Scrub() : entry with {
            Opens = from days in Days
                    from held in bound.Value
                    select new FieldList(() => Month(bound, days, held, minDay, maxDay, Bounded, context)),
        };

        bool Fits(TDate candidate) => min.ForAll(low => candidate.CompareTo(low) >= 0) && max.ForAll(high => candidate.CompareTo(high) <= 0);

        Option<TDate> Bounded(TDate candidate)
            => (min.Exists(low => candidate.CompareTo(low) < 0) ? min : max.Exists(high => candidate.CompareTo(high) > 0) ? max : Some(candidate)).Filter(Fits);

        Option<TDate> End(TDate held, int sign)
            => (sign < 0 ? min : max).Filter(Fits)
                || Bounded(Positioned(held, sign < 0 ? 0d : 1d, StepSize.Normal));

        Option<TDate> Placed(TDate held, double share, StepSize size) => Bounded(Positioned(held, double.Clamp(share, 0d, 1d), size));

        View Scrub() => FieldGrips.Scrubbed(
            new Interaction.Drag<TDate>(bound, Grips.Of<TDate>(
                held => Grips.Numbered([UnitPoint.Center.Vector with { X = (float)Share(held) }]),
                (held, grip, modifiers) => Placed(held, grip.At.X, modifiers.StepSize)) with {
                Adjusted = Some((TDate held, Key _, Adjustment change) => change switch {
                    Adjustment.Step step => Try.lift(() => Shifted(held, step.Count, step.StepSize)).Run().Match(Succ: Bounded, Fail: _ => End(held, step.Count)),
                    Adjustment.End end => End(held, end.Sign),
                    Adjustment.Number number => Placed(held, number.Value, StepSize.Normal),
                }),
            }) {
                Fine = fine,
                Face = (_, _) => new View.Layers {
                    Spoken = (Accessible.Derived with {
                        Role = AccessRole.Slider,
                        Value = bound.Value.Map<AccessValue>(held => new AccessValue.Text(Display(held))),
                    }).Describing(bound),
                },
            }, entry).Stretched(PhysicalAxis.Horizontal).Showing(bound);
    }

    private static Key.Named DayKey(LocalDate date) => new(LocalDatePattern.Iso.Format(date));

    private static View.Flex Month(Bound<TDate> bound, Lens<TDate, LocalDate> days, TDate held, Option<LocalDate> min, Option<LocalDate> max,
        Func<TDate, Option<TDate>> bounded, BuildContext context) {
        CultureInfo culture = bound.Formatted(context.Format).Culture;
        LocalDate shown = days.Get(held);
        YearMonth month = shown.ToYearMonth();
        DateInterval span = month.ToDateInterval();
        DayOfWeek first = culture.DateTimeFormat.FirstDayOfWeek;
        int leading = (span.Start.DayOfWeek.ToDayOfWeek() - first + NodaConstants.DaysPerWeek) % NodaConstants.DaysPerWeek;
        int weeks = (leading + span.Length - 1) / NodaConstants.DaysPerWeek + 1;
        Seq<int> weekdays = toSeq(Range(0, NodaConstants.DaysPerWeek)).Strict();
        int lastYear = shown.Calendar.MaxYear;
        bool firstMonth = shown.Year == shown.Calendar.MinYear && shown.Month is 1;
        bool lastMonth = shown.Year == lastYear && shown.Month == shown.Calendar.GetMonthsInYear(lastYear);
        Seq<Option<(Key Key, LocalDate Date)>> cells = toSeq(Enumerable.Range(-leading, weeks * NodaConstants.DaysPerWeek))
            .Map(offset => (firstMonth && offset < 0) || (lastMonth && offset >= span.Length)
                ? Option<(Key, LocalDate)>.None
                : span.Start.PlusDays(offset) is var day ? Some<(Key, LocalDate)>((DayKey(day), day)) : None).Strict();
        Seq<(Key Key, LocalDate Date)> enabled = cells.Somes().Filter(day => min.ForAll(low => day.Date >= low) && max.ForAll(high => day.Date <= high)).Strict();
        HashMap<Key, LocalDate> byKey = toHashMap(enabled);
        YearMonthPattern headerPattern = YearMonthPattern.Create("G", culture, month);
        LocalDatePattern spokenPattern = LocalDatePattern.Create("D", culture).WithCalendar(shown.Calendar);

        View Nav(int sign, bool year) {
            Option<LocalDate> Target(LocalDate day) => Try.lift(() => year ? day.PlusYears(sign) : day.PlusMonths(sign)).Run().ToOption()
                .Map(next => max.Fold(min.Fold(next, LocalDate.Max), LocalDate.Min))
                .Filter(next => year ? int.Sign(next.Year.CompareTo(day.Year)) == sign
                    : int.Sign(next.ToYearMonth().CompareTo(day.ToYearMonth())) == sign);
            return Clock.Navigation(bound, held, sign, year, context,
                current => Target(days.Get(current)).Bind(day => bounded(days.Set(day, current))),
                current => culture.WithDigits(headerPattern.Format(days.Get(current).ToYearMonth())));
        }

        Interaction.Choose choose = new(enabled.Map(static cell => cell.Key), Keyed.Chosen(bound, current => Some<Key>(DayKey(days.Get(current))),
            (current, key) => byKey.Find(key).Bind(date => bounded(days.Set(date, current))))) { Picks = true };
        Seq<View> headers = weekdays.Map(offset => (View)new View.Text(culture.DateTimeFormat.GetAbbreviatedDayName((DayOfWeek)(((int)first + offset) % NodaConstants.DaysPerWeek))) {
            Role = TypeRole.Note,
            Spoken = Accessible.Derived with {
                Role = AccessRole.GridCell,
                Grid = new AccessGrid { RowIndex = 0, ColumnIndex = offset, IsHeader = true },
            },
        });
        View Cell(Func<View, Key, View> member, int row, int column, Key key, LocalDate date) {
            bool selectable = byKey.ContainsKey(key);
            View cell = new View.Text(culture.Figure(date.Day)) {
                Key = key,
                Role = TypeRole.Body,
                Style = new(StyleRole.Cell) {
                    States = (date == shown ? [StyleState.Chosen] : HashSet<StyleState>())
                        .Union(date.Month == shown.Month ? [] : [StyleState.Muted])
                        .Union(selectable ? [] : [StyleState.Disabled]),
                },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.GridCell,
                    Label = culture.WithDigits(spokenPattern.Format(date)),
                    Grid = new AccessGrid { RowIndex = row + 1, ColumnIndex = column },
                },
            };
            return selectable ? member(cell, key) : cell;
        }

        View calendar = choose.Drawn(member => new View.Grid(new Tracks(weekdays.Map(static _ => Sizing.Fill)),
            headers.Cons(toSeq(Range(0, weeks)).Map(row => weekdays.Map(column => cells[row * NodaConstants.DaysPerWeek + column]
                .Map(day => Cell(member, row, column, day.Key, day.Date)).IfNone(static () => new View.Layers()))))) {
            Key = new Key.Named(nameof(Days)).Under(bound.Key),
            Spoken = Accessible.Derived with {
                Role = AccessRole.Grid,
                Label = bound.Name,
                Grid = new AccessGrid { RowCount = weeks + 1, ColumnCount = NodaConstants.DaysPerWeek },
            },
        });
        return new(PhysicalAxis.Vertical,
            new View.Flex(PhysicalAxis.Horizontal,
                Nav(-1, year: true),
                Nav(-1, year: false),
                new View.Text(culture.WithDigits(headerPattern.Format(month))) { Role = TypeRole.Title, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
                Nav(1, year: false),
                Nav(1, year: true)) {
                Align = UnitPoint.Center,
            },
            calendar) {
            Gap = Gap.Row,
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Clock {
    internal static LocalDate Epoch { get; } = new(2000, 1, 1);

    internal static Clock<LocalDate> Dates { get; } = new(
        static held => (double)(held.Day - 1) / (Slots(held) - 1),
        static (held, share, size) => {
            int stride = size == StepSize.Coarse ? NodaConstants.DaysPerWeek : 1;
            int last = Slots(held) - 1;
            int slot = (int)double.Min(Slot(share, (double)last / stride) * stride, last);
            return new LocalDate(held.Year, held.Month, slot + 1, held.Calendar);
        },
        static (held, units, size) => size == StepSize.Coarse ? held.PlusMonths(units) : held.PlusDays(units)) {
        Days = Some(Lens.identity<LocalDate>()),
    };

    internal static Clock<LocalDateTime> Moments { get; } = new(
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
    };

    internal static Clock<YearMonth> Months { get; } = new(
        static held => (double)(held.Month - 1) / (held.Calendar.GetMonthsInYear(held.Year) - 1),
        static (held, share, _) => new YearMonth(held.Year, (int)Slot(share, held.Calendar.GetMonthsInYear(held.Year) - 1) + 1, held.Calendar),
        static (held, units, size) => size == StepSize.Coarse ? held.OnDayOfMonth(1).PlusYears(units).ToYearMonth() : held.PlusMonths(units));

    internal static Fin<LocalDate> InCalendar(LocalDate day, CalendarSystem calendar)
        => day.Calendar == calendar ? day : Try.lift(() => day.WithCalendar(calendar)).Run()
            .MapFail(error => Fault.Of(SkiaReason.Range, day, inner: error));

    internal static View Navigation<TDate>(Bound<TDate> bound, TDate shown, int sign, bool year, BuildContext context,
        Func<TDate, Option<TDate>> move, Func<TDate, string> describe, bool doubleChevron = true) where TDate : notnull {
        string key = (sign < 0, year) switch {
            (true, true) => "Date.PreviousYear",
            (true, false) => "Date.PreviousMonth",
            (false, true) => "Date.NextYear",
            (false, false) => "Date.NextMonth",
        };
        Option<TDate> destination = move(shown);
        CultureInfo culture = bound.Formatted(context.Format).Culture;
        View chevron = FieldGrips.Chevron((sign < 0) != context.RightToLeft);
        return Buttons.Pressable([year && doubleChevron ? new View.Flex(PhysicalAxis.Horizontal, chevron, chevron) { Align = UnitPoint.Center } : chevron],
            destination.Map<Interaction>(_ => new Interaction.Press(_ => bound.Edited(new Edit<TDate>(EditPhase.Commit, current => move(current).IfNone(current))))),
            Accessible.Derived with { Label = Readout.Words.Write(culture, key, ("period", destination.Map(describe).IfNone("none"))) }) with {
            Key = new Key.Named(key).Under(bound.Key),
        };
    }

    private static int Slots(LocalDate date) => date.Calendar.GetDaysInMonth(date.Year, date.Month);

    private static double Slot(double share, double last) => double.Round(share * last, MidpointRounding.ToEven);

    internal static Clock<LocalTime> Times(bool cyclic) {
        long last = LocalTime.MaxValue.NanosecondOfDay;
        static long Unit(StepSize size) => size == StepSize.Fine ? NodaConstants.NanosecondsPerSecond
            : size == StepSize.Coarse ? NodaConstants.NanosecondsPerHour : NodaConstants.NanosecondsPerMinute;
        return new(held => (double)held.NanosecondOfDay / last,
            (_, share, size) => LocalTime.FromNanosecondsSinceMidnight((long)Slot(share, last / Unit(size)) * Unit(size)),
            (held, units, size) => cyclic
                ? held.PlusNanoseconds(units % (NodaConstants.NanosecondsPerDay / Unit(size)) * Unit(size))
                : LocalTime.FromNanosecondsSinceMidnight((long)double.Clamp(held.NanosecondOfDay + units * (double)Unit(size), 0d, last)));
    }
}
