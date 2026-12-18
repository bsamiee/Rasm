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

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DateField<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlForm Form { get; init; } = ControlForm.Bar;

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
            Bound<LocalDate> date => Daily(date, system, context),
            Bound<LocalTime> time => Clock.Times.Dated(time, Form, LocalTimePattern.Create("T", culture), context),
            Bound<LocalDateTime> moment => Clock.Moments.Dated(
                moment.Focused(held => Some(held.WithCalendar(system)), static (held, shown) => shown.WithCalendar(held.Calendar)),
                Form,
                LocalDateTimePattern.Create("G", culture).WithCalendar(system),
                context),
            Bound<DateInterval> interval => new Flex(PhysicalAxis.Horizontal,
                Daily(interval.Focused(static held => Some(held.Start), static (held, start) => Spanned(start, held.End)) with { Key = new Key.Named(nameof(DateInterval.Start)).Under(interval.Key) }, system, context),
                new Layers { Style = new(StyleRole.Chevron) },
                Daily(interval.Focused(static held => Some(held.End), static (held, end) => Spanned(held.Start, end)) with { Key = new Key.Named(nameof(DateInterval.End)).Under(interval.Key) }, system, context)) {
                Align = UnitPoint.Center,
            },
            _ => new Reading<T>(Value).Drawn(context),
        };
        return Reading.Marked(drawn, Value) with { BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill } };
    }

    private View Daily(Bound<LocalDate> date, CalendarSystem system, Context context)
        => Clock.Dates.Dated(
            date.Focused(held => Some(held.WithCalendar(system)), static (held, shown) => shown.WithCalendar(held.Calendar)),
            Form,
            LocalDatePattern.Create("d", context.Format.Culture).WithCalendar(system),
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

    internal View Dated(Bound<TDate> bound, ControlForm form, IPattern<TDate> pattern, Context context) {
        View entry = new TextField(bound.Focused(held => Some(pattern.Format(held)), (_, typed) => pattern.Parse(typed) switch {
            { Success: true } parsed => parsed.Value,
            var failed => Fault.Of(UIReason.Unreadable, typed, inner: Error.New(failed.Exception)),
        }));
        return form == ControlForm.Scrub
            ? new View.Grid(new Tracks(Sizing.Content, Sizing.Fill), Seq(
                new Part.Drag<TDate>(bound, new Grips<TDate>(
                    held => [new Grip(Grips.Keyed(0), new Vector2(Share(held), (float)Fraction.Half))],
                    (held, targets, modifiers) => (targets.Head.Map(target => Moved(held, target.At.X, (modifiers.HasFlag(KeyModifiers.Shift), modifiers.HasFlag(KeyModifiers.Option)) switch {
                        (true, _) => Gear.Coarse,
                        (_, true) => Gear.Fine,
                        _ => Gear.Normal,
                    })).IfNone(held), HashMap<Key, Option<Key>>())) {
                    Incremented = Some<Func<TDate, Key, int, Gear, Option<TDate>>>((held, _, sign, gear) => Some(Shifted(held, sign, gear))),
                }) {
                    Ground = Some(CursorShape.Resizing(PhysicalAxis.Horizontal)),
                }.Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), new View.Text(bound.Name) { Role = TypeRole.Label, MaxLines = 1 }),
                entry))
            : Days.Bind(days => bound.Value.Map(held => (View)new View.Opening(entry, new Lazy<View>(() => Month(bound, days, held, context))))).IfNone(entry);
    }

    private static View.Flex Month(Bound<TDate> bound, Lens<TDate, LocalDate> days, TDate held, Context context) {
        CultureInfo culture = context.Format.Culture;
        LocalDate shown = days.Get(held);
        DayOfWeek first = culture.DateTimeFormat.FirstDayOfWeek;
        LocalDate start = shown.With(DateAdjusters.StartOfMonth).With(DateAdjusters.PreviousOrSame(first.ToIsoDayOfWeek()));
        int weeks = Period.Between(start, shown.With(DateAdjusters.EndOfMonth), PeriodUnits.Days).Days / NodaConstants.DaysPerWeek + 1;
        Seq<int> weekdays = toSeq(Range(0, NodaConstants.DaysPerWeek)).Strict();
        View Arrow(int direction) => Form.Arrow(direction, new Part.Press(_ => bound.Write(EditPhase.Commit, days.Set(shown.PlusMonths(direction), held))));
        return new(PhysicalAxis.Vertical,
            new View.Flex(PhysicalAxis.Horizontal,
                Arrow(-1),
                new View.Text(YearMonthPattern.Create("G", culture).Format(shown.ToYearMonth())) { Role = TypeRole.Title, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
                Arrow(1)) {
                Align = UnitPoint.Center,
            },
            new View.Grid(
                new Tracks(weekdays.Map(static _ => Sizing.Fill)),
                weekdays.Map(offset => (View)new View.Text(culture.DateTimeFormat.AbbreviatedDayNames[((int)first + offset) % NodaConstants.DaysPerWeek]) { Role = TypeRole.Note })
                    .Cons(toSeq(Range(0, weeks)).Map(row => weekdays.Map(column => start.PlusDays(row * NodaConstants.DaysPerWeek + column)).Map(date => (View)new View.Text(date.Day.ToString(culture)) {
                        Role = TypeRole.Body,
                        Style = new(StyleRole.Cell) { States = (date == shown ? [StyleState.Chosen] : HashSet<StyleState>()).Union(date.Month == shown.Month ? [] : [StyleState.Muted]) },
                        Behavior = Behavior.None with { Part = new Part.Press(_ => bound.Write(EditPhase.Commit, days.Set(date, held))) },
                        Spoken = Accessible.Derived with { Role = AccessRole.GridCell },
                    }))))) {
            Gap = Gap.Row,
            Spoken = Accessible.Derived with { Role = AccessRole.Grid, Label = bound.Name },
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
