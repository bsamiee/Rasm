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
    private static readonly int s_week = Enum.GetValues<DayOfWeek>().Length;
    private static readonly Clock<LocalDate> s_dates = new(
        static held => (held.Day - 1, held.Calendar.GetDaysInMonth(held.Year, held.Month)),
        static (held, units, gear) => gear.Switch(
            (Held: held, Units: units),
            fine: static step => step.Held.PlusDays(step.Units),
            normal: static step => step.Held.PlusDays(step.Units),
            coarse: static step => step.Held.PlusYears(step.Units))) {
        Days = Some(Lens<LocalDate, LocalDate>.New(static held => held, static day => _ => day)),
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
                Controls.Form.Focused(moment, moment.Key, moment.Name, held => Some(held.WithCalendar(system)), static (held, shown) => FinSucc(shown.WithCalendar(held.Calendar))),
                LocalDateTimePattern.Create("G", culture),
                s_moments,
                context),
            Bound<DateInterval> interval => new View.Stack(PhysicalAxis.Horizontal,
                Daily(Controls.Form.Focused(interval, new Key.Named(nameof(DateInterval.Start)).Under(interval.Key), interval.Name, static held => Some(held.Start), static (held, start) => Spanned(start, held.End)), system, context),
                new View.Layers { Style = new(StyleRole.Chevron) },
                Daily(Controls.Form.Focused(interval, new Key.Named(nameof(DateInterval.End)).Under(interval.Key), interval.Name, static held => Some(held.End), static (held, end) => Spanned(held.Start, end)), system, context)) {
                Align = UnitPoint.Center,
            },
            _ => new Reading<T>(Value).Drawn(context),
        };
        return drawn with {
            Style = drawn.Style with { States = drawn.Style.States.Union(Reading.Marks(Value)) },
            Sizing = drawn.Sizing with { Width = Sizing.Fill },
            Spoken = drawn.Spoken with { Label = Value.Name, Help = Value.Help },
        };
    }

    private View Daily(Bound<LocalDate> date, CalendarSystem system, Context context)
        => Dated(
            Controls.Form.Focused(date, date.Key, date.Name, held => Some(held.WithCalendar(system)), static (held, shown) => FinSucc(shown.WithCalendar(held.Calendar))),
            LocalDatePattern.Create("d", context.Format.Culture),
            s_dates,
            context);

    private View Dated<TDate>(Bound<TDate> bound, IPattern<TDate> pattern, Clock<TDate> clock, Context context) where TDate : notnull {
        View entry = new TextField(Controls.Form.Focused(bound, bound.Key, bound.Name, held => Some(pattern.Format(held)), (_, typed) => pattern.Parse(typed) switch {
            { Success: true } parsed => FinSucc(parsed.Value),
            var failed => Fault.Of(UIReason.Unreadable, typed, inner: Error.New(failed.Exception)),
        }));
        return Form == ControlForm.Scrub
            ? new View.Grid(new Tracks(Sizing.Content, Sizing.Fill), Seq(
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
                }.Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), new View.Text(bound.Name) { Role = TypeRole.Label, Layout = new() { MaxLines = 1 } }),
                entry))
            : clock.Days.Bind(days => bound.Value.Map(held => (View)new View.Opening(entry, new Lazy<View>(() => Month(bound, days, held, context))))).IfNone(entry);
    }

    private static View Month<TDate>(Bound<TDate> bound, Lens<TDate, LocalDate> days, TDate held, Context context) where TDate : notnull {
        CultureInfo culture = context.Format.Culture;
        LocalDate shown = days.Get(held);
        DayOfWeek first = culture.DateTimeFormat.FirstDayOfWeek;
        LocalDate start = shown.With(DateAdjusters.StartOfMonth).With(DateAdjusters.PreviousOrSame(first.ToIsoDayOfWeek()));
        int weeks = (Period.Between(start, shown.With(DateAdjusters.EndOfMonth), PeriodUnits.Days).Days / s_week) + 1;
        return new View.Stack(PhysicalAxis.Vertical,
            new View.Stack(PhysicalAxis.Horizontal,
                Turned(bound, days.Set(shown.PlusMonths(-1), held), -1),
                new View.Text(LocalDatePattern.Create("Y", culture).Format(shown)) { Role = TypeRole.Title, Sizing = BoxSizing.Content with { Width = Sizing.Fill } },
                Turned(bound, days.Set(shown.PlusMonths(1), held), 1)) {
                Align = UnitPoint.Center,
            },
            new View.Grid(
                new Tracks(toSeq(Range(0, s_week)).Map(static _ => Sizing.Fill)),
                toSeq(Range(0, weeks)).Map(row => toSeq(Range(0, s_week)).Map(column => start.PlusDays((row * s_week) + column)).Map(date => (View)new View.Text(date.Day.ToString(culture)) {
                    Role = TypeRole.Body,
                    Style = new(StyleRole.Cell) { States = (date == shown ? [StyleState.Chosen] : HashSet<StyleState>()).Union(date.Month == shown.Month ? [] : [StyleState.Disabled]) },
                    Behavior = Behavior.None with { Part = new Part.Press(_ => bound.Write(EditPhase.Commit, days.Set(date, held))) },
                    Spoken = Accessible.Derived with { Role = AccessRole.GridCell },
                }))
                    .Cons(toSeq(Range(0, s_week)).Map(offset => (View)new View.Text(culture.DateTimeFormat.AbbreviatedDayNames[((int)first + offset) % s_week]) { Role = TypeRole.Note })))) {
            Gap = Gap.Row,
            Spoken = Accessible.Derived with { Role = AccessRole.Grid, Label = bound.Name },
        };
    }

    private static View Turned<TDate>(Bound<TDate> bound, TDate turned, int sign) where TDate : notnull
        => new View.Layers {
            Style = new(StyleRole.Chevron) { Transform = sign < 0 ? Some(SKMatrix.CreateScale(-1f, 1f)) : None },
            Behavior = Behavior.None with { Part = new Part.Press(_ => bound.Write(EditPhase.Commit, turned)) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    // --- [VALUES]

    private static Fin<DateInterval> Spanned(LocalDate start, LocalDate end)
        => Fault.Unless(start.Calendar == end.Calendar && start <= end, UIReason.Order, (start, end)).Map(_ => new DateInterval(start, end));

    // --- [CLOCKS]

    private sealed record Clock<TDate>(Func<TDate, (int Index, int Count)> Placed, Func<TDate, int, Gear, TDate> Shifted) where TDate : notnull {
        public Option<Lens<TDate, LocalDate>> Days { get; init; }

        public float Share(TDate held) => (float)Placed(held).Index / Units(held);

        public TDate Moved(TDate held, float share, Gear gear) => Shifted(held, (int)float.Round(share * Units(held)) - Placed(held).Index, gear);

        private int Units(TDate held) => int.Max(Placed(held).Count - 1, 1);
    }
}
