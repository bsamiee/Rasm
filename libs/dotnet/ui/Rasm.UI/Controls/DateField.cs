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
    private static readonly Clock<LocalDate> s_dates = new(
        static held => (held.Day - 1, held.Calendar.GetDaysInMonth(held.Year, held.Month)),
        static (held, units, gear) => gear.Switch(
            (Held: held, Units: units),
            fine: static step => step.Held.PlusDays(step.Units),
            normal: static step => step.Held.PlusDays(step.Units),
            coarse: static step => step.Held.PlusYears(step.Units))) {
        Days = Some(Lens.identity<LocalDate>()),
    };
    private static readonly Clock<LocalTime> s_times = new(
        static held => (held.Minute, NodaConstants.MinutesPerHour),
        static (held, units, gear) => gear.Switch(
            (Held: held, Units: units),
            fine: static step => step.Held.PlusSeconds(step.Units),
            normal: static step => step.Held.PlusMinutes(step.Units),
            coarse: static step => step.Held.PlusHours(step.Units)));
    private static readonly Clock<LocalDateTime> s_moments = new(
        static held => (held.Day - 1, held.Calendar.GetDaysInMonth(held.Year, held.Month)),
        static (held, units, gear) => gear.Switch(
            (Held: held, Units: units),
            fine: static step => step.Held.PlusHours(step.Units),
            normal: static step => step.Held.PlusDays(step.Units),
            coarse: static step => step.Held.PlusYears(step.Units))) {
        Days = Some(Lens<LocalDateTime, LocalDate>.New(static held => held.Date, static day => held => day + held.TimeOfDay)),
    };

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
            Bound<LocalTime> time => Dated(time, LocalTimePattern.Create("T", culture), s_times, context),
            Bound<LocalDateTime> moment => Dated(
                moment.Focused(held => Some(held.WithCalendar(system)), static (held, shown) => shown.WithCalendar(held.Calendar)),
                LocalDateTimePattern.Create("G", culture).WithCalendar(system),
                s_moments,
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
        => Dated(
            date.Focused(held => Some(held.WithCalendar(system)), static (held, shown) => shown.WithCalendar(held.Calendar)),
            LocalDatePattern.Create("d", context.Format.Culture).WithCalendar(system),
            s_dates,
            context);

    private View Dated<TDate>(Bound<TDate> bound, IPattern<TDate> pattern, Clock<TDate> clock, Context context) where TDate : notnull {
        View entry = new TextField(bound.Focused(held => Some(pattern.Format(held)), (_, typed) => pattern.Parse(typed) switch {
            { Success: true } parsed => parsed.Value,
            var failed => Fault.Of(UIReason.Unreadable, typed, inner: Error.New(failed.Exception)),
        }));
        return Form == ControlForm.Scrub
            ? new Grid(new Tracks(Sizing.Content, Sizing.Fill), Seq(
                new Part.Drag<TDate>(bound, new Grips<TDate>(
                    held => [new Grip(Grips.Keyed(0), new Vector2(clock.Share(held), (float)Fraction.Half))],
                    (held, targets, modifiers) => (targets.Head.Map(target => clock.Moved(held, target.At.X, (modifiers.HasFlag(KeyModifiers.Shift), modifiers.HasFlag(KeyModifiers.Option)) switch {
                        (true, _) => Gear.Coarse,
                        (_, true) => Gear.Fine,
                        _ => Gear.Normal,
                    })).IfNone(held), HashMap<Key, Option<Key>>())) {
                    Incremented = (held, _, sign) => Some(clock.Shifted(held, sign, Gear.Normal)),
                }) {
                    Ground = Some(CursorShape.Resizing(PhysicalAxis.Horizontal)),
                }.Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), new Text(bound.Name) { Role = TypeRole.Label, Layout = new() { MaxLines = 1 } }),
                entry))
            : clock.Days.Bind(days => bound.Value.Map(held => (View)new Opening(entry, new Lazy<View>(() => Month(bound, days, held, context))))).IfNone(entry);
    }

    private static Flex Month<TDate>(Bound<TDate> bound, Lens<TDate, LocalDate> days, TDate held, Context context) where TDate : notnull {
        CultureInfo culture = context.Format.Culture;
        LocalDate shown = days.Get(held);
        DayOfWeek first = culture.DateTimeFormat.FirstDayOfWeek;
        LocalDate start = shown.With(DateAdjusters.StartOfMonth).With(DateAdjusters.PreviousOrSame(first.ToIsoDayOfWeek()));
        int weeks = Period.Between(start, shown.With(DateAdjusters.EndOfMonth), PeriodUnits.Days).Days / NodaConstants.DaysPerWeek + 1;
        Seq<int> weekdays = toSeq(Range(0, NodaConstants.DaysPerWeek)).Strict();
        View Arrow(int direction) => Controls.Form.Arrow(direction,
            new Part.Press(_ => bound.Write(EditPhase.Commit, days.Set(shown.PlusMonths(direction), held))));
        return new(PhysicalAxis.Vertical,
            new Flex(PhysicalAxis.Horizontal,
                Arrow(-1),
                new Text(LocalDatePattern.Create("Y", culture).WithCalendar(shown.Calendar).Format(shown)) { Role = TypeRole.Title, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
                Arrow(1)) {
                Align = UnitPoint.Center,
            },
            new Grid(
                new Tracks(weekdays.Map(static _ => Sizing.Fill)),
                weekdays.Map(offset => (View)new Text(culture.DateTimeFormat.AbbreviatedDayNames[((int)first + offset) % NodaConstants.DaysPerWeek]) { Role = TypeRole.Note })
                    .Cons(toSeq(Range(0, weeks)).Map(row => weekdays.Map(column => start.PlusDays(row * NodaConstants.DaysPerWeek + column)).Map(date => (View)new Text(date.Day.ToString(culture)) {
                        Role = TypeRole.Body,
                        Style = new(StyleRole.Cell) { States = (date == shown ? [StyleState.Chosen] : HashSet<StyleState>()).Union(date.Month == shown.Month ? [] : [StyleState.Disabled]) },
                        Behavior = Behavior.None with { Part = new Part.Press(_ => bound.Write(EditPhase.Commit, days.Set(date, held))) },
                        Spoken = Accessible.Derived with { Role = AccessRole.GridCell },
                    }))))) {
            Gap = Gap.Row,
            Spoken = Accessible.Derived with { Role = AccessRole.Grid, Label = bound.Name },
        };
    }

    // --- [VALUES]

    private static Fin<DateInterval> Spanned(LocalDate start, LocalDate end)
        => Fault.Unless(start.Calendar == end.Calendar && start <= end, UIReason.Order, (start, end)).Map(_ => new DateInterval(start, end));

    // --- [CLOCKS]

    private sealed record Clock<TDate>(Func<TDate, (int Index, int Count)> Placed, Func<TDate, int, Gear, TDate> Shifted) where TDate : notnull {
        public Option<Lens<TDate, LocalDate>> Days { get; init; }

        public float Share(TDate held) {
            (int index, int count) = Placed(held);
            return (float)index / int.Max(count - 1, 1);
        }

        public TDate Moved(TDate held, float share, Gear gear) {
            (int index, int count) = Placed(held);
            return Shifted(held, (int)float.Round(share * int.Max(count - 1, 1), MidpointRounding.ToEven) - index, gear);
        }
    }
}
