using System.Globalization;
using NodaTime;
using NodaTime.Text;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DateField<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlForm Form { get; init; } = ControlForm.Bar;
    public Option<LocalDate> Min { get; init; }
    public Option<LocalDate> Max { get; init; }
    public Option<LocalTime> MinTime { get; init; }
    public Option<LocalTime> MaxTime { get; init; }
    public Option<Factor> Fine { get; init; }
    public Option<string> Pattern { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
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

        View drawn = Value switch {
            Bound<LocalDate> date => Daily(date, Min, Max),
            Bound<LocalTime> time => Clock.Times(MinTime.IsNone && MaxTime.IsNone).Dated(time, Form, Fine,
                basis => new CompositePatternBuilder<LocalTime> {
                    { LocalTimePattern.Create(Pattern.IfNone("T"), culture, basis), static _ => true },
                    { LocalTimePattern.Create("T", culture, basis), static _ => false },
                    { LocalTimePattern.Create("t", culture, basis), static _ => false },
                    { LocalTimePattern.VariablePrecisionIso, held => Pattern.IsNone && held.NanosecondOfSecond is not 0 },
                }.Build(), MinTime || Some(LocalTime.Midnight), MaxTime || Some(LocalTime.MaxValue), LocalTime.Midnight, context),
            Bound<LocalDateTime> moment => Timed(moment),
            Bound<YearMonth> month => Monthly(month),
            Bound<DateInterval> interval => Interval(interval),
            _ => new Reading<T>(Value).Drawn(context),
        };
        return Reading.Marked(drawn, Value) with { BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill } };

        View Daily(Bound<LocalDate> date, Option<LocalDate> lower, Option<LocalDate> upper) {
            LocalDate seed = (date.Value || date.Reference || date.Default).IfNone(Clock.Epoch);
            CalendarSystem calendar = Calendar(seed, lower, upper);
            Bound<LocalDate> projected = date.Focused(held => Clock.InCalendar(held, calendar).ToOption(),
                static (held, day) => Clock.InCalendar(day, held.Calendar), restored: date.Restored);
            return Clock.Dates.Dated(projected, Form, Fine, basis => new CompositePatternBuilder<LocalDate> {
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
            return Clock.Moments.Dated(projected, Form, Fine, basis => new CompositePatternBuilder<LocalDateTime> {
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
            View entry = Clock.Months.Dated(month, Form, Fine, basis => new CompositePatternBuilder<YearMonth> {
                { YearMonthPattern.Create(Pattern.IfNone("G"), culture, basis), static _ => true },
                { YearMonthPattern.Iso.WithTemplateValue(basis), static _ => false },
            }.Build(), low, high, seed, context,
                held => Clock.InCalendar(held.OnDayOfMonth(1), calendar).Map(static day => day.ToYearMonth()));
            return Form == ControlForm.Scrub || !month.Settable ? entry
                : new Opening(entry, () => Months(month.Value.IfNone(seed))) { Key = new Key.Named(nameof(Months)).Under(month.Key) };

            View Months(YearMonth shown) {
                YearMonthPattern labels = YearMonthPattern.Create("MMMM", culture, shown);
                YearMonthPattern heading = YearMonthPattern.Create("G", culture, shown);
                return new Flex(PhysicalAxis.Vertical,
                    new Flex(PhysicalAxis.Horizontal,
                        Year(-1), new Text(shown.Year.ToString(culture)) { Role = TypeRole.Title }.Stretched(PhysicalAxis.Horizontal), Year(1)) { Align = UnitPoint.Center },
                    new ChoiceField<YearMonth>(new Chosen<YearMonth>.One(month)) {
                        Arrangement = new Arrangement.List(),
                        Offered = toSeq(Range(1, calendar.GetMonthsInYear(shown.Year))).Map(slot => new YearMonth(shown.Year, slot, calendar)).Filter(Fits),
                        Identity = Some<Func<YearMonth, Key>>(held => new Key.Named(YearMonthPattern.Iso.Format(held))),
                        Face = held => new Item<YearMonth>(labels.Format(held)),
                    }) { Gap = Gap.Row };

                bool Fits(YearMonth value) => low.ForAll(first => value >= first) && high.ForAll(last => value <= last);

                Option<YearMonth> Destination(YearMonth current, int sign)
                    => Try.lift(() => Clock.Months.Shifted(current, sign, Gear.Coarse)).Run().ToOption()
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
            return new Flex(PhysicalAxis.Horizontal,
                Daily(Endpoint(start: true), min, interval.Value.Map(held => max.Fold(held.End, LocalDate.Min)) || max),
                FieldGrips.Chevron(context.RightToLeft),
                Daily(Endpoint(start: false), interval.Value.Map(held => min.Fold(held.Start, LocalDate.Max)) || min, max)) { Align = UnitPoint.Center };

            Bound<LocalDate> Endpoint(bool start) => interval.Focused(
                held => Some(start ? held.Start : held.End), (held, day) => {
                    (LocalDate from, LocalDate to) = start ? (day, held.End) : (held.Start, day);
                    return from <= to ? new DateInterval(from, to) : Fault.Of(SkiaReason.Order, (from, to));
                }) with { Key = new Key.Named(start ? nameof(DateInterval.Start) : nameof(DateInterval.End)).Under(interval.Key) };
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Clock {
    internal static LocalDate Epoch { get; } = new(2000, 1, 1);

    internal static Fin<LocalDate> InCalendar(LocalDate day, CalendarSystem calendar)
        => day.Calendar == calendar ? day : Try.lift(() => day.WithCalendar(calendar)).Run()
            .MapFail(error => Fault.Of(SkiaReason.Range, day, inner: error));

    internal static View Navigation<TDate>(Bound<TDate> bound, TDate shown, int sign, bool year, Context context,
        Func<TDate, Option<TDate>> move, Func<TDate, string> describe, bool doubleChevron = true) where TDate : notnull {
        string key = (sign < 0, year) switch {
            (true, true) => "Date.PreviousYear",
            (true, false) => "Date.PreviousMonth",
            (false, true) => "Date.NextYear",
            (false, false) => "Date.NextMonth",
        };
        Option<TDate> destination = move(shown);
        CultureInfo culture = bound.Formatted(context.Format).Culture;
        string label = Messages.Of(typeof(View).Assembly).Write(culture, key, ("period", destination.Map(describe).IfNone("none")));
        View chevron = FieldGrips.Chevron((sign < 0) != context.RightToLeft);
        View glyph = year && doubleChevron ? new View.Flex(PhysicalAxis.Horizontal, chevron, chevron) { Align = UnitPoint.Center } : chevron;
        return new View.Layers(glyph) {
            Key = new Key.Named(key).Under(bound.Key),
            Style = new(StyleRole.Button) { States = destination.IsSome ? [] : [StyleState.Disabled] },
            Behavior = Behavior.None with {
                Part = destination.Map<Part>(_ => new Part.Press(_ => bound.Edited(new Edit<TDate>(EditPhase.Commit, current => move(current).IfNone(current))))),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = label },
        };
    }

    private static int Slots(LocalDate date) => date.Calendar.GetDaysInMonth(date.Year, date.Month);

    private static double Slot(double share, double last) => double.Round(share * last, MidpointRounding.ToEven);

    internal static Clock<LocalDate> Dates { get; } = new(
        static held => (double)(held.Day - 1) / (Slots(held) - 1),
        static (held, share, gear) => {
            int stride = gear == Gear.Coarse ? NodaConstants.DaysPerWeek : 1;
            int last = Slots(held) - 1;
            int slot = (int)double.Min(Slot(share, (double)last / stride) * stride, last);
            return new LocalDate(held.Year, held.Month, slot + 1, held.Calendar);
        },
        static (held, units, gear) => gear == Gear.Coarse ? held.PlusMonths(units) : held.PlusDays(units)) {
        Days = Some(Lens.identity<LocalDate>()),
    };

    internal static Clock<LocalTime> Times(bool cyclic) {
        long last = LocalTime.MaxValue.NanosecondOfDay;
        static long Unit(Gear gear) => gear == Gear.Fine ? NodaConstants.NanosecondsPerSecond
            : gear == Gear.Coarse ? NodaConstants.NanosecondsPerHour : NodaConstants.NanosecondsPerMinute;
        return new(held => (double)held.NanosecondOfDay / last,
            (_, share, gear) => LocalTime.FromNanosecondsSinceMidnight((long)Slot(share, last / Unit(gear)) * Unit(gear)),
            (held, units, gear) => cyclic
                ? held.PlusNanoseconds(units % (NodaConstants.NanosecondsPerDay / Unit(gear)) * Unit(gear))
                : LocalTime.FromNanosecondsSinceMidnight((long)double.Clamp(held.NanosecondOfDay + units * (double)Unit(gear), 0d, last)));
    }

    internal static Clock<LocalDateTime> Moments { get; } = new(
        static held => ((held.Day - 1) * NodaConstants.HoursPerDay + (double)held.Hour) / (Slots(held.Date) * NodaConstants.HoursPerDay - 1),
        static (held, share, gear) => {
            int days = Slots(held.Date);
            double hour = share * (days * NodaConstants.HoursPerDay - 1d);
            return gear == Gear.Fine
                ? held.PlusHours((long)double.Round(hour, MidpointRounding.ToEven) - (held.Day - 1L) * NodaConstants.HoursPerDay - held.Hour)
                : Dates.Positioned(held.Date, double.Clamp((hour - held.Hour) / ((days - 1d) * NodaConstants.HoursPerDay), 0d, 1d), gear).At(held.TimeOfDay);
        },
        static (held, units, gear) => gear == Gear.Fine ? held.PlusHours(units)
            : gear == Gear.Coarse ? held.PlusMonths(units) : held.PlusDays(units)) {
        Days = Some(Lens<LocalDateTime, LocalDate>.New(static held => held.Date, static day => held => day + held.TimeOfDay)),
    };

    internal static Clock<YearMonth> Months { get; } = new(
        static held => (double)(held.Month - 1) / (held.Calendar.GetMonthsInYear(held.Year) - 1),
        static (held, share, _) => new YearMonth(held.Year, (int)Slot(share, held.Calendar.GetMonthsInYear(held.Year) - 1) + 1, held.Calendar),
        static (held, units, gear) => gear == Gear.Coarse ? held.OnDayOfMonth(1).PlusYears(units).ToYearMonth() : held.PlusMonths(units));
}

file sealed record Clock<TDate>(
    Func<TDate, double> Share,
    Func<TDate, double, Gear, TDate> Positioned,
    Func<TDate, int, Gear, TDate> Shifted) where TDate : notnull, IComparable<TDate> {
    internal Option<Lens<TDate, LocalDate>> Days { get; init; }

    internal View Dated(Bound<TDate> bound, ControlForm form, Option<Factor> fine, Func<TDate, IPattern<TDate>> patterns,
        Option<TDate> min, Option<TDate> max, TDate seed, Context context, Func<TDate, Fin<TDate>>? normalize = null) {
        Option<LocalDate> minDay = from days in Days from low in min select days.Get(low);
        Option<LocalDate> maxDay = from days in Days from high in max select days.Get(high);
        IPattern<TDate> pattern = patterns((bound.Value || bound.Reference || bound.Default).IfNone(seed));
        string Display(TDate held) => pattern.Format(held);
        View entry = TextField.Projected(bound, Display, (held, typed) => patterns(held.IfNone(seed)).Parse(TextField.DecimalDigits(typed)) switch {
            { Success: true } parsed => (normalize?.Invoke(parsed.Value) ?? parsed.Value)
                .Bind<TDate>(value => Fits(value) ? value : Fault.Of(SkiaReason.Range, typed)),
            var failed => Fault.Of(SkiaReason.Unreadable, typed, inner: Error.New(failed.Exception)),
        });
        return form == ControlForm.Scrub ? Scrub() : Days
            .Filter(_ => bound.Settable)
            .Bind(days => bound.Value.Map<View>(held => new View.Opening(entry, () => Month(bound, days, held, minDay, maxDay, Bounded, context)) {
                Key = new Key.Named("Calendar").Under(bound.Key),
            }))
            .IfNone(entry);

        bool Fits(TDate candidate) => min.ForAll(low => candidate.CompareTo(low) >= 0) && max.ForAll(high => candidate.CompareTo(high) <= 0);

        Option<TDate> Bounded(TDate candidate)
            => (min.Exists(low => candidate.CompareTo(low) < 0) ? min : max.Exists(high => candidate.CompareTo(high) > 0) ? max : Some(candidate)).Filter(Fits);

        Option<TDate> End(TDate held, int sign)
            => (sign < 0 ? min : max).Filter(Fits)
                || Bounded(Positioned(held, sign < 0 ? 0d : 1d, Gear.Normal));

        View Scrub() => FieldGrips.Scrubbed(
            new Part.Drag<TDate>(bound, FieldGrips.Fixed<TDate>(
                held => [new Grip(Grips.Keyed(0), FieldGrips.OnTrack(PhysicalAxis.Horizontal, Share(held)))],
                (held, _, at, gear) => Bounded(Positioned(held, double.Clamp(at.X, 0d, 1d), gear))) with {
                Incremented = Some<Func<TDate, Key, int, Gear, KeyModifiers, Option<TDate>>>((held, _, steps, gear, _) =>
                    Try.lift(() => Shifted(held, steps, gear)).Run().Match(Succ: Bounded, Fail: _ => End(held, steps))),
                Endpoint = Some<Func<TDate, Key, int, Option<TDate>>>((held, _, sign) => End(held, sign)),
            }) {
                Fine = fine,
                Face = (_, _) => new View.Layers {
                    Spoken = Reading.Described(bound, Accessible.Derived with {
                        Role = AccessRole.Slider,
                        Value = bound.Value.Map<AccessValue>(held => new AccessValue.Text(Display(held))),
                    }),
                },
            }, entry);
    }

    private static Key.Named DayKey(LocalDate date) => new(LocalDatePattern.Iso.Format(date));

    private static View.Flex Month(Bound<TDate> bound, Lens<TDate, LocalDate> days, TDate held, Option<LocalDate> min, Option<LocalDate> max,
        Func<TDate, Option<TDate>> bounded, Context context) {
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
                current => headerPattern.Format(days.Get(current).ToYearMonth()));
        }

        Bound<Selection> selected = bound.Focused(
            heldValue => Some<Selection>(new Selection.One(Some<Key>(DayKey(days.Get(heldValue))))),
            (heldValue, selection) => selection.Lead
                .Bind(byKey.Find)
                .Bind(date => bounded(days.Set(date, heldValue)))
                .ToFin(Fault.Of(SkiaReason.Range, bound.Key)));
        Part.Choose choose = new(enabled.Map(static cell => cell.Key), selected);
        Seq<View> headers = weekdays.Map(offset => (View)new View.Text(culture.DateTimeFormat.GetAbbreviatedDayName((DayOfWeek)(((int)first + offset) % NodaConstants.DaysPerWeek))) {
            Role = TypeRole.Note,
            Spoken = Accessible.Derived with {
                Role = AccessRole.GridCell,
                Grid = new AccessGrid { RowIndex = 0, ColumnIndex = offset, IsHeader = true },
            },
        });
        View Cell(Func<View, Key, View> member, int row, int column, Key key, LocalDate date) {
            bool selectable = byKey.ContainsKey(key);
            View cell = new View.Text(date.Day.ToString(culture)) {
                Key = key,
                Role = TypeRole.Body,
                Style = new(StyleRole.Cell) {
                    States = (date == shown ? [StyleState.Chosen] : HashSet<StyleState>())
                        .Union(date.Month == shown.Month ? [] : [StyleState.Muted])
                        .Union(selectable ? [] : [StyleState.Disabled]),
                },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.GridCell,
                    Label = spokenPattern.Format(date),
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
                new View.Text(headerPattern.Format(month)) { Role = TypeRole.Title, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
                Nav(1, year: false),
                Nav(1, year: true)) {
                Align = UnitPoint.Center,
            },
            calendar) {
            Gap = Gap.Row,
        };
    }
}
