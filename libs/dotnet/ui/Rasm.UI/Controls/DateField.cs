using System.Globalization;
using System.Numerics;
using NodaTime;
using NodaTime.Text;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DateField<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlForm Form { get; init; } = ControlForm.Bar;
    public Option<LocalDate> Min { get; init; }
    public Option<LocalDate> Max { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        CultureInfo culture = context.Format.Culture;
        CalendarSystem system = culture.DateTimeFormat.Calendar switch {
            PersianCalendar => CalendarSystem.PersianAstronomical,
            HijriCalendar => CalendarSystem.IslamicBcl,
            UmAlQuraCalendar => CalendarSystem.UmAlQura,
            HebrewCalendar => CalendarSystem.HebrewCivil,
            JulianCalendar => CalendarSystem.Julian,
            _ => CalendarSystem.Gregorian,
        };
        View drawn = Value switch {
            Bound<LocalDate> date => Daily(date, system, Min, Max, context),
            Bound<LocalTime> time => Clock.Times.Dated(time, Form, LocalTimePattern.Create("T", culture), None, None, context),
            Bound<LocalDateTime> moment => Clock.Moments.Dated(
                moment.Focused(held => Some(held.WithCalendar(system)), static (held, shown) => shown.WithCalendar(held.Calendar)),
                Form,
                LocalDateTimePattern.Create("G", culture).WithCalendar(system),
                Min,
                Max,
                context),
            Bound<DateInterval> interval => new Flex(PhysicalAxis.Horizontal,
                Daily(
                    interval.Focused(static held => Some(held.Start), static (held, start) => Spanned(start, held.End)) with { Key = new Key.Named(nameof(DateInterval.Start)).Under(interval.Key) },
                    system,
                    Min,
                    interval.Value.Map(static held => held.End).Match(Some: end => Max.Map(high => high < end ? high : end).IfNone(end), None: () => Max),
                    context),
                new Layers { Style = new(StyleRole.Chevron) },
                Daily(
                    interval.Focused(static held => Some(held.End), static (held, end) => Spanned(held.Start, end)) with { Key = new Key.Named(nameof(DateInterval.End)).Under(interval.Key) },
                    system,
                    interval.Value.Map(static held => held.Start).Match(Some: start => Min.Map(low => low > start ? low : start).IfNone(start), None: () => Min),
                    Max,
                    context)) {
                Align = UnitPoint.Center,
            },
            _ => new Reading<T>(Value).Drawn(context),
        };
        return Reading.Marked(drawn, Value) with { BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill } };
    }

    private View Daily(Bound<LocalDate> date, CalendarSystem system, Option<LocalDate> min, Option<LocalDate> max, Context context)
        => Clock.Dates.Dated(
            date.Focused(held => Some(held.WithCalendar(system)), static (held, shown) => shown.WithCalendar(held.Calendar)),
            Form,
            LocalDatePattern.Create("d", context.Format.Culture).WithCalendar(system),
            min,
            max,
            context);

    // --- [VALUES]

    private static Fin<DateInterval> Spanned(LocalDate start, LocalDate end)
        => Fault.Unless(start.Calendar == end.Calendar && start <= end, UIReason.Order, (start, end)).Map(_ => new DateInterval(start, end));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Clock {
    internal static Clock<LocalDate> Dates { get; } = new(
        static held => (held.Day - 1, held.Calendar.GetDaysInMonth(held.Year, held.Month)),
        static (held, units, gear) => gear.Switch(
            (Held: held, Units: units),
            fine: static step => step.Held.PlusDays(step.Units),
            normal: static step => step.Held.PlusDays(step.Units),
            coarse: static step => step.Held.PlusYears(step.Units))) {
        Days = Some(Lens.identity<LocalDate>()),
    };

    internal static Clock<LocalTime> Times { get; } = new(
        static held => (held.Minute, NodaConstants.MinutesPerHour),
        static (held, units, gear) => gear.Switch(
            (Held: held, Units: units),
            fine: static step => step.Held.PlusSeconds(step.Units),
            normal: static step => step.Held.PlusMinutes(step.Units),
            coarse: static step => step.Held.PlusHours(step.Units)));

    internal static Clock<LocalDateTime> Moments { get; } = new(
        static held => (held.Day - 1, held.Calendar.GetDaysInMonth(held.Year, held.Month)),
        static (held, units, gear) => gear.Switch(
            (Held: held, Units: units),
            fine: static step => step.Held.PlusHours(step.Units),
            normal: static step => step.Held.PlusDays(step.Units),
            coarse: static step => step.Held.PlusYears(step.Units))) {
        Days = Some(Lens<LocalDateTime, LocalDate>.New(static held => held.Date, static day => held => day + held.TimeOfDay)),
    };
}

file sealed record Clock<TDate>(Func<TDate, (int Index, int Count)> Placed, Func<TDate, int, Gear, TDate> Shifted) where TDate : notnull {
    internal Option<Lens<TDate, LocalDate>> Days { get; init; }

    internal View Dated(Bound<TDate> bound, ControlForm form, IPattern<TDate> pattern, Option<LocalDate> min, Option<LocalDate> max, Context context) {
        View entry = new TextField(bound.Focused(held => Some(pattern.Format(held)), (_, typed) => pattern.Parse(typed) switch {
            { Success: true } parsed => Days.Match(
                Some: days => InRange(days.Get(parsed.Value), min, max)
                    ? Fin.Succ(parsed.Value)
                    : Fault.Of(UIReason.Order, typed),
                None: () => Fin.Succ(parsed.Value)),
            var failed => Fault.Of(UIReason.Unreadable, typed, inner: Error.New(failed.Exception)),
        }));
        if (form == ControlForm.Scrub) {
            View label = new View.Text(bound.Name) {
                Role = TypeRole.Label,
                MaxLines = 1,
                Style = bound.Settable ? Look.None : Look.None with { States = [StyleState.Disabled] },
            };
            View handle = bound.Settable
                ? new Part.Drag<TDate>(bound, new Grips<TDate>(
                    held => [new Grip(Grips.Keyed(0), new Vector2(Share(held), (float)Fraction.Half))],
                    (held, targets, modifiers) => (targets.Head.Map(target => Bounded(Moved(held, target.At.X, (modifiers.HasFlag(KeyModifiers.Shift), modifiers.HasFlag(KeyModifiers.Option)) switch {
                        (true, _) => Gear.Coarse,
                        (_, true) => Gear.Fine,
                        _ => Gear.Normal,
                    }), min, max)).IfNone(held), HashMap<Key, Option<Key>>())) {
                    Incremented = Some<Func<TDate, Key, int, Gear, Option<TDate>>>((held, _, sign, gear) => Some(Bounded(Shifted(held, sign, gear), min, max))),
                }) {
                    Ground = Some(CursorShape.Resizing(PhysicalAxis.Horizontal)),
                }.Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), label)
                : label;
            return new View.Grid(new Tracks(Sizing.Content, Sizing.Fill), Seq(handle, entry));
        }

        return Days
            .Filter(_ => bound.Settable)
            .Bind(days => bound.Value.Map(held => (View)new View.Opening(entry, new Lazy<View>(() => Month(bound, days, held, min, max, context))) {
                Key = new Key.Named("Calendar").Under(bound.Key),
            }))
            .IfNone(entry);
    }

    private TDate Bounded(TDate value, Option<LocalDate> min, Option<LocalDate> max)
        => Days.Map(days => days.Set(Clamped(days.Get(value), min, max), value)).IfNone(value);

    private static bool InRange(LocalDate date, Option<LocalDate> min, Option<LocalDate> max)
        => min.ForAll(low => date >= low.WithCalendar(date.Calendar))
            && max.ForAll(high => date <= high.WithCalendar(date.Calendar));

    private static LocalDate Clamped(LocalDate date, Option<LocalDate> min, Option<LocalDate> max) {
        LocalDate floored = min.Map(low => low.WithCalendar(date.Calendar)).Filter(low => date < low).IfNone(date);
        return max.Map(high => high.WithCalendar(date.Calendar)).Filter(high => floored > high).IfNone(floored);
    }

    private static Key DayKey(LocalDate date) => new Key.Named(date.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture));

    private static View.Flex Month(Bound<TDate> bound, Lens<TDate, LocalDate> days, TDate held, Option<LocalDate> min, Option<LocalDate> max, Context context) {
        CultureInfo culture = context.Format.Culture;
        LocalDate shown = days.Get(held);
        Option<LocalDate> minDate = min.Map(low => low.WithCalendar(shown.Calendar));
        Option<LocalDate> maxDate = max.Map(high => high.WithCalendar(shown.Calendar));
        DayOfWeek first = culture.DateTimeFormat.FirstDayOfWeek;
        LocalDate start = shown.With(DateAdjusters.StartOfMonth).With(DateAdjusters.PreviousOrSame(first.ToIsoDayOfWeek()));
        int weeks = Period.Between(start, shown.With(DateAdjusters.EndOfMonth), PeriodUnits.Days).Days / NodaConstants.DaysPerWeek + 1;
        Seq<int> weekdays = toSeq(Range(0, NodaConstants.DaysPerWeek)).Strict();
        Seq<LocalDate> visibleDates = toSeq(Range(0, weeks * NodaConstants.DaysPerWeek)).Map(offset => start.PlusDays(offset)).Strict();
        HashMap<Key, LocalDate> byKey = toHashMap(visibleDates.Map(static date => (DayKey(date), date)));
        Seq<Key> enabledKeys = visibleDates.Filter(date => InRange(date, minDate, maxDate)).Map(DayKey).Strict();
        YearMonthPattern headerPattern = YearMonthPattern.Create("G", culture).WithCalendar(shown.Calendar);
        LocalDatePattern spokenPattern = LocalDatePattern.Create("D", culture).WithCalendar(shown.Calendar);
        bool canPrevYear = minDate.ForAll(low => shown.Year > low.Year);
        bool canPrevMonth = minDate.ForAll(low => shown.With(DateAdjusters.StartOfMonth) > low);
        bool canNextMonth = maxDate.ForAll(high => shown.With(DateAdjusters.EndOfMonth) < high);
        bool canNextYear = maxDate.ForAll(high => shown.Year < high.Year);
        View Nav(int sign, string slot, LocalDate target, bool enabled, bool doubleArrow) {
            LocalDate clamped = Clamped(target, minDate, maxDate);
            string word = Messages.Of(typeof(View).Assembly).Write(culture, sign < 0 ? "Back" : "Next");
            string label = $"{word} {headerPattern.Format(clamped.ToYearMonth())}";
            View Chevron() => new View.Layers { Style = new(StyleRole.Chevron) { Transform = sign < 0 ? Some(SKMatrix.CreateScale(-1f, 1f)) : None } };
            View glyph = doubleArrow ? new View.Flex(PhysicalAxis.Horizontal, Chevron(), Chevron()) { Align = UnitPoint.Center } : Chevron();
            return new View.Layers(glyph) {
                Key = new Key.Named(slot).Under(bound.Key),
                Style = new(StyleRole.Button) { States = enabled ? [] : [StyleState.Disabled] },
                Behavior = enabled
                    ? Behavior.None with { Part = new Part.Press(_ => bound.Write(EditPhase.Commit, days.Set(clamped, held))) }
                    : Behavior.None,
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = label },
            };
        }

        Bound<Selection> selected = bound.Focused(
            heldValue => Some<Selection>(new Selection.One(Some(DayKey(days.Get(heldValue))))),
            (heldValue, selection) => selection.Lead
                .Bind(byKey.Find)
                .Filter(date => InRange(date, minDate, maxDate))
                .ToFin(Fault.Of(UIReason.Missing, bound.Key))
                .Map(date => days.Set(date, heldValue)));
        Part.Choose choose = new(enabledKeys, selected);
        View calendar = choose.Drawn(member => new View.Grid(
            new Tracks(weekdays.Map(static _ => Sizing.Fill)),
            weekdays.Map(offset => (View)new View.Text(culture.DateTimeFormat.AbbreviatedDayNames[((int)first + offset) % NodaConstants.DaysPerWeek]) {
                Role = TypeRole.Note,
                Spoken = Accessible.Derived with {
                    Role = AccessRole.GridCell,
                    Grid = new AccessGrid { RowIndex = 0, ColumnIndex = offset, IsHeader = true },
                },
            }).Cons(toSeq(Range(0, weeks)).Map(row => weekdays.Map(column => {
                LocalDate date = start.PlusDays(row * NodaConstants.DaysPerWeek + column);
                bool enabled = InRange(date, minDate, maxDate);
                Key key = DayKey(date);
                View cell = new View.Text(date.Day.ToString(culture)) {
                    Key = key,
                    Role = TypeRole.Body,
                    Style = new(StyleRole.Cell) {
                        States = (date == shown ? [StyleState.Chosen] : HashSet<StyleState>())
                            .Union(date.Month == shown.Month ? [] : [StyleState.Muted])
                            .Union(enabled ? [] : [StyleState.Disabled]),
                    },
                    Spoken = Accessible.Derived with {
                        Role = AccessRole.GridCell,
                        Label = spokenPattern.Format(date),
                        Grid = new AccessGrid { RowIndex = row + 1, ColumnIndex = column },
                    },
                };
                return enabled ? member(cell, key) : cell;
            })))) {
            Key = new Key.Named("Days").Under(bound.Key),
            Spoken = Accessible.Derived with {
                Role = AccessRole.Grid,
                Label = bound.Name,
                Grid = new AccessGrid { RowCount = weeks + 1, ColumnCount = NodaConstants.DaysPerWeek },
            },
        });
        return new(PhysicalAxis.Vertical,
            new View.Flex(PhysicalAxis.Horizontal,
                Nav(-1, "PreviousYear", shown.PlusYears(-1), canPrevYear, doubleArrow: true),
                Nav(-1, "PreviousMonth", shown.PlusMonths(-1), canPrevMonth, doubleArrow: false),
                new View.Text(headerPattern.Format(shown.ToYearMonth())) { Role = TypeRole.Title, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
                Nav(1, "NextMonth", shown.PlusMonths(1), canNextMonth, doubleArrow: false),
                Nav(1, "NextYear", shown.PlusYears(1), canNextYear, doubleArrow: true)) {
                Align = UnitPoint.Center,
            },
            calendar) {
            Gap = Gap.Row,
        };
    }

    private float Share(TDate held) {
        (int index, int count) = Placed(held);
        return (float)index / int.Max(count - 1, 1);
    }

    private TDate Moved(TDate held, float share, Gear gear) {
        (int index, int count) = Placed(held);
        return Shifted(held, (int)float.Round(share * int.Max(count - 1, 1), MidpointRounding.ToEven) - index, gear);
    }
}
