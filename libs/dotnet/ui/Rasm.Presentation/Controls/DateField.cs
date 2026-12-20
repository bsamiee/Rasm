using System.Globalization;
using System.Numerics;
using NodaTime;
using NodaTime.Text;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Controls;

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
        Option<LocalDate> min = Min.Map(date => date.WithCalendar(system));
        Option<LocalDate> max = Max.Map(date => date.WithCalendar(system));
        View drawn = Value switch {
            Bound<LocalDate> date => Daily(date, min, max),
            Bound<LocalTime> time => Clock.Times.Dated(time, Form, LocalTimePattern.Create("T", culture), None, None, context),
            Bound<LocalDateTime> moment => Clock.Moments.Dated(
                moment.Focused(held => Some(held.WithCalendar(system)), static (held, shown) => shown.WithCalendar(held.Calendar)),
                Form,
                LocalDateTimePattern.Create("G", culture).WithCalendar(system),
                min,
                max,
                context),
            Bound<DateInterval> interval => new Flex(PhysicalAxis.Horizontal,
                Daily(
                    interval.Focused(static held => Some(held.Start), static (held, start) => Spanned(start, held.End)) with { Key = new Key.Named(nameof(DateInterval.Start)).Under(interval.Key) },
                    min,
                    interval.Value.Map(held => max.Fold(held.End.WithCalendar(system), LocalDate.Min)) || max),
                new Layers { Style = new(StyleRole.Chevron) },
                Daily(
                    interval.Focused(static held => Some(held.End), static (held, end) => Spanned(held.Start, end)) with { Key = new Key.Named(nameof(DateInterval.End)).Under(interval.Key) },
                    interval.Value.Map(held => min.Fold(held.Start.WithCalendar(system), LocalDate.Max)) || min,
                    max)) {
                Align = UnitPoint.Center,
            },
            _ => new Reading<T>(Value).Drawn(context),
        };
        return Reading.Marked(drawn, Value) with { BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill } };

        View Daily(Bound<LocalDate> date, Option<LocalDate> lower, Option<LocalDate> upper)
            => Clock.Dates.Dated(
                date.Focused(held => Some(held.WithCalendar(system)), static (held, shown) => shown.WithCalendar(held.Calendar)),
                Form, LocalDatePattern.Create("d", culture).WithCalendar(system), lower, upper, context);
    }

    // --- [VALUES]

    private static Fin<DateInterval> Spanned(LocalDate start, LocalDate end)
        => Fault.Unless(start.Calendar == end.Calendar && start <= end, PresentationReason.Order, (start, end)).Map(_ => new DateInterval(start, end));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Clock {
    internal static Clock<LocalDate> Dates { get; } = new(
        static held => (held.Day - 1, held.Calendar.GetDaysInMonth(held.Year, held.Month)),
        static (held, units, gear) => gear == Gear.Coarse ? held.PlusYears(units) : held.PlusDays(units)) {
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
            { Success: true } parsed => Days.ForAll(days => InRange(days.Get(parsed.Value), min, max)) ? parsed.Value : Fault.Of(PresentationReason.Order, typed),
            var failed => Fault.Of(PresentationReason.Unreadable, typed, inner: Error.New(failed.Exception)),
        }));
        return form == ControlForm.Scrub ? Scrub() : Days
            .Filter(_ => bound.Settable)
            .Bind(days => bound.Value.Map<View>(held => new View.Opening(entry, new Lazy<View>(() => Month(bound, days, held, min, max, context))) {
                Key = new Key.Named("Calendar").Under(bound.Key),
            }))
            .IfNone(entry);

        TDate Adjust(TDate held, int units, Gear gear) {
            TDate next = Shifted(held, units, gear);
            return Days.Map(days => days.Set(Clamped(days.Get(next), min, max), next)).IfNone(next);
        }

        View Scrub() {
            View label = new View.Text(bound.Name) {
                Role = TypeRole.Label,
                MaxLines = 1,
                Style = bound.Settable ? Look.None : Look.None with { States = [StyleState.Disabled] },
            };
            View handle = bound.Settable
                ? new Part.Drag<TDate>(bound, new Grips<TDate>(
                    held => [new Grip(Grips.Keyed(0), new Vector2(Share(held), (float)Fraction.Half))],
                    (held, targets, modifiers) => (targets.Head.Map(target => {
                        (int index, int count) = Placed(held);
                        return Adjust(held, (int)float.Round(target.At.X * (count - 1), MidpointRounding.ToEven) - index, Gear.Adjusting(modifiers));
                    }).IfNone(held), [])) {
                    Incremented = Some<Func<TDate, Key, int, Gear, Option<TDate>>>((held, _, sign, gear) => Adjust(held, sign, gear)),
                }) {
                    Ground = Some(CursorShape.Resizing(PhysicalAxis.Horizontal)),
                }.Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), label)
                : label;
            return new View.Grid(new Tracks(Sizing.Content, Sizing.Fill), Seq(handle, entry));
        }

        float Share(TDate held) {
            (int index, int count) = Placed(held);
            return (float)index / (count - 1);
        }
    }

    private static bool InRange(LocalDate date, Option<LocalDate> min, Option<LocalDate> max)
        => min.ForAll(low => date >= low) && max.ForAll(high => date <= high);

    private static LocalDate Clamped(LocalDate date, Option<LocalDate> min, Option<LocalDate> max)
        => max.Fold(min.Fold(date, LocalDate.Max), LocalDate.Min);

    private static Key.Named DayKey(LocalDate date) => new(LocalDatePattern.Iso.Format(date));

    private static View.Flex Month(Bound<TDate> bound, Lens<TDate, LocalDate> days, TDate held, Option<LocalDate> min, Option<LocalDate> max, Context context) {
        CultureInfo culture = context.Format.Culture;
        LocalDate shown = days.Get(held);
        YearMonth month = shown.ToYearMonth();
        DateInterval span = month.ToDateInterval();
        DayOfWeek first = culture.DateTimeFormat.FirstDayOfWeek;
        int leading = (span.Start.DayOfWeek.ToDayOfWeek() - first + NodaConstants.DaysPerWeek) % NodaConstants.DaysPerWeek;
        int weeks = (leading + span.Length - 1) / NodaConstants.DaysPerWeek + 1;
        bool firstYear = shown.Year == shown.Calendar.MinYear;
        bool lastYear = shown.Year == shown.Calendar.MaxYear;
        bool firstMonth = firstYear && shown.Month is 1;
        bool lastMonth = lastYear && shown.Month == shown.Calendar.GetMonthsInYear(shown.Year);
        Seq<int> weekdays = toSeq(Range(0, NodaConstants.DaysPerWeek)).Strict();
        Seq<Option<(Key Key, LocalDate Date)>> cells = toSeq(Range(-leading, weeks * NodaConstants.DaysPerWeek))
            .Map(offset => (firstMonth && offset < 0) || (lastMonth && offset >= span.Length) ? None : Some(span.Start.PlusDays(offset)))
            .Map(static date => date.Map<(Key, LocalDate)>(static day => (DayKey(day), day))).Strict();
        Seq<(Key Key, LocalDate Date)> enabled = cells.Somes().Filter(day => InRange(day.Date, min, max)).Strict();
        HashMap<Key, LocalDate> byKey = toHashMap(enabled);
        YearMonthPattern headerPattern = YearMonthPattern.Create("G", culture, month);
        LocalDatePattern spokenPattern = LocalDatePattern.Create("D", culture).WithCalendar(shown.Calendar);

        View Nav(int sign, string slot, bool year) {
            bool available = (sign < 0, year) switch {
                (true, true) => !firstYear && min.ForAll(low => shown.Year > low.Year),
                (true, false) => !firstMonth && min.ForAll(low => span.Start > low),
                (false, true) => !lastYear && max.ForAll(high => shown.Year < high.Year),
                (false, false) => !lastMonth && max.ForAll(high => span.End < high),
            };
            LocalDate clamped = available ? Clamped(year ? shown.PlusYears(sign) : shown.PlusMonths(sign), min, max) : shown;
            string word = Messages.Of(typeof(View).Assembly).Write(culture, sign < 0 ? "Back" : "Next");
            string label = $"{word} {headerPattern.Format(clamped.ToYearMonth())}";
            View Chevron() => new View.Layers { Style = new(StyleRole.Chevron) { Transform = sign < 0 ? Some(SKMatrix.CreateScale(-1f, 1f)) : None } };
            View glyph = year ? new View.Flex(PhysicalAxis.Horizontal, Chevron(), Chevron()) { Align = UnitPoint.Center } : Chevron();
            return new View.Layers(glyph) {
                Key = new Key.Named(slot).Under(bound.Key),
                Style = new(StyleRole.Button) { States = available ? [] : [StyleState.Disabled] },
                Behavior = available
                    ? Behavior.None with { Part = new Part.Press(_ => bound.Write(EditPhase.Commit, days.Set(clamped, held))) }
                    : Behavior.None,
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = label },
            };
        }

        Bound<Selection> selected = bound.Focused(
            heldValue => Some<Selection>(new Selection.One(Some<Key>(DayKey(days.Get(heldValue))))),
            (heldValue, selection) => selection.Lead
                .Bind(byKey.Find)
                .ToFin(Fault.Of(PresentationReason.Missing, bound.Key))
                .Map(date => days.Set(date, heldValue)));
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
                Nav(-1, "PreviousYear", year: true),
                Nav(-1, "PreviousMonth", year: false),
                new View.Text(headerPattern.Format(month)) { Role = TypeRole.Title, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
                Nav(1, "NextMonth", year: false),
                Nav(1, "NextYear", year: true)) {
                Align = UnitPoint.Center,
            },
            calendar) {
            Gap = Gap.Row,
        };
    }
}
