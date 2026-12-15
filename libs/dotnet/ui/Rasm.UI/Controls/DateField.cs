using System.Globalization;
using NodaTime.Text;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DateField<T>(Bound<T> Value) : View.Component where T : notnull {
    private static readonly int s_week = Enum.GetValues<DayOfWeek>().Length;

    public ControlForm Form { get; init; } = ControlForm.Bar;

    // --- [DRAWING]

    public override View Drawn(Context context) {
        CultureInfo culture = context.Format.Culture;
        NodaTime.CalendarSystem system = Calendar(culture.DateTimeFormat.Calendar);
        View drawn = Value switch {
            Bound<NodaTime.LocalDate> date => Daily(date, system, context),
            Bound<NodaTime.LocalTime> time => Dated(time, LocalTimePattern.Create("T", culture), None, (
                Seconds: static held => held.TickOfDay / (double)NodaTime.NodaConstants.TicksPerSecond,
                Placed: static (_, seconds) => NodaTime.LocalTime.FromTicksSinceMidnight(long.Clamp((long)(seconds * NodaTime.NodaConstants.TicksPerSecond), 0L, NodaTime.NodaConstants.TicksPerDay - 1L)),
                Span: static _ => (Low: 0d, High: NodaTime.NodaConstants.SecondsPerDay),
                Step: NodaTime.Duration.FromSeconds(1)), context),
            Bound<NodaTime.LocalDateTime> moment => Dated(
                Controls.Form.Focused(moment, moment.Key, moment.Name, held => Some(held.WithCalendar(system)), static (held, shown) => FinSucc(shown.WithCalendar(held.Calendar))),
                LocalDateTimePattern.Create("G", culture),
                Some((Day: (Func<NodaTime.LocalDateTime, NodaTime.LocalDate>)(static held => held.Date), Dated: (Func<NodaTime.LocalDateTime, NodaTime.LocalDate, NodaTime.LocalDateTime>)(static (held, day) => day + held.TimeOfDay))), (
                    Seconds: static held => Seconds(held.Date) + (held.TimeOfDay.TickOfDay / (double)NodaTime.NodaConstants.TicksPerSecond),
                    Placed: static (held, seconds) => Placed(held.Date, seconds) + NodaTime.LocalTime.FromTicksSinceMidnight(
                        (long)((seconds - (double.Floor(seconds / NodaTime.NodaConstants.SecondsPerDay) * NodaTime.NodaConstants.SecondsPerDay)) * NodaTime.NodaConstants.TicksPerSecond)),
                    Span: static held => (Low: Seconds(held.Date), High: Seconds(held.Date) + NodaTime.NodaConstants.SecondsPerDay),
                    Step: NodaTime.Duration.FromMinutes(1)), context),
            Bound<NodaTime.DateInterval> interval => new View.Stack(PhysicalAxis.Horizontal,
                Daily(Controls.Form.Focused(interval, new Key.Named(nameof(NodaTime.DateInterval.Start)).Under(interval.Key), interval.Name, static held => Some(held.Start), static (held, start) => Spanned(start, held.End)), system, context),
                new View.Layers { Style = new(StyleRole.Chevron) },
                Daily(Controls.Form.Focused(interval, new Key.Named(nameof(NodaTime.DateInterval.End)).Under(interval.Key), interval.Name, static held => Some(held.End), static (held, end) => Spanned(held.Start, end)), system, context)) {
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

    private View Daily(Bound<NodaTime.LocalDate> date, NodaTime.CalendarSystem system, Context context)
        => Dated(
            Controls.Form.Focused(date, date.Key, date.Name, held => Some(held.WithCalendar(system)), static (held, shown) => FinSucc(shown.WithCalendar(held.Calendar))),
            LocalDatePattern.Create("d", context.Format.Culture),
            Some((Day: (Func<NodaTime.LocalDate, NodaTime.LocalDate>)(static held => held), Dated: (Func<NodaTime.LocalDate, NodaTime.LocalDate, NodaTime.LocalDate>)(static (_, day) => day))), (
                Seconds: Seconds,
                Placed: Placed,
                Span: static held => (Low: Seconds(held.With(NodaTime.DateAdjusters.StartOfMonth)), High: Seconds(held.With(NodaTime.DateAdjusters.EndOfMonth))),
                Step: NodaTime.Duration.FromDays(1)),
            context);

    private View Dated<TDate>(
        Bound<TDate> bound,
        IPattern<TDate> pattern,
        Option<(Func<TDate, NodaTime.LocalDate> Day, Func<TDate, NodaTime.LocalDate, TDate> Dated)> days,
        (Func<TDate, double> Seconds, Func<TDate, double, TDate> Placed, Func<TDate, (double Low, double High)> Span, NodaTime.Duration Step) clock,
        Context context) where TDate : notnull {
        View entry = new TextField(Controls.Form.Focused(bound, bound.Key, bound.Name, held => Some(pattern.Format(held)), (_, typed) => Parsed(pattern, typed)));
        return Form == ControlForm.Scrub
            ? new Bar<double>(Controls.Form.Focused(bound, bound.Key, bound.Name, held => Some(clock.Seconds(held)), (held, seconds) => FinSucc(clock.Placed(held, seconds))) with {
                Domain = new Domain<double>.Measured(new Scale(new Quantity.Time(clock.Step)) { Step = clock.Step.TotalSeconds, Usual = bound.Value.Map(clock.Span) }),
            }) {
                Form = ControlForm.Scrub,
            }
            : days.Bind(day => bound.Value.Map(held => (View)new View.Opening(entry, new Lazy<View>(() => Month(bound, day, held, context))) { Trigger = new Trigger.Press() })).IfNone(entry);
    }

    private static View Month<TDate>(Bound<TDate> bound, (Func<TDate, NodaTime.LocalDate> Day, Func<TDate, NodaTime.LocalDate, TDate> Dated) day, TDate held, Context context) where TDate : notnull {
        CultureInfo culture = context.Format.Culture;
        NodaTime.LocalDate shown = day.Day(held);
        DayOfWeek first = culture.DateTimeFormat.FirstDayOfWeek;
        NodaTime.LocalDate start = shown.With(NodaTime.DateAdjusters.StartOfMonth).With(NodaTime.DateAdjusters.PreviousOrSame(first.ToIsoDayOfWeek()));
        int weeks = (NodaTime.Period.Between(start, shown.With(NodaTime.DateAdjusters.EndOfMonth), NodaTime.PeriodUnits.Days).Days / s_week) + 1;
        return new View.Stack(PhysicalAxis.Vertical,
            new View.Stack(PhysicalAxis.Horizontal,
                Shifted(bound, day, held, shown, -1),
                new View.Text(LocalDatePattern.Create("Y", culture).Format(shown)) { Role = TypeRole.Title, Sizing = BoxSizing.Content with { Width = Sizing.Fill } },
                Shifted(bound, day, held, shown, 1)) {
                Align = UnitPoint.Center,
            },
            new View.Grid(
                new Tracks(toSeq(Range(0, s_week)).Map(static _ => Sizing.Fill)),
                toSeq(Range(0, weeks)).Map(row => toSeq(Range(0, s_week)).Map(column => Chosen(bound, day, held, shown, start.PlusDays((row * s_week) + column), culture)))
                    .Cons(toSeq(Range(0, s_week)).Map(offset => (View)new View.Text(culture.DateTimeFormat.AbbreviatedDayNames[((int)first + offset) % s_week]) { Role = TypeRole.Note })))) {
            Gap = Gap.Row,
            Spoken = Accessible.Derived with { Role = AccessRole.Grid, Label = bound.Name },
        };
    }

    private static View Chosen<TDate>(Bound<TDate> bound, (Func<TDate, NodaTime.LocalDate> Day, Func<TDate, NodaTime.LocalDate, TDate> Dated) day, TDate held, NodaTime.LocalDate shown, NodaTime.LocalDate date, CultureInfo culture)
        where TDate : notnull
        => new View.Text(date.Day.ToString(culture)) {
            Role = TypeRole.Body,
            Style = new(StyleRole.Cell) { States = (date == shown ? [StyleState.Chosen] : HashSet<StyleState>()).Union(date.Month == shown.Month ? [] : [StyleState.Disabled]) },
            Behavior = Behavior.None with { Part = new Part.Press(_ => bound.Write(EditPhase.Commit, day.Dated(held, date))) },
            Spoken = Accessible.Derived with { Role = AccessRole.GridCell },
        };

    private static View Shifted<TDate>(Bound<TDate> bound, (Func<TDate, NodaTime.LocalDate> Day, Func<TDate, NodaTime.LocalDate, TDate> Dated) day, TDate held, NodaTime.LocalDate shown, int sign)
        where TDate : notnull
        => new View.Layers {
            Style = new(StyleRole.Chevron) { Transform = sign < 0 ? Some(SKMatrix.CreateScale(-1f, 1f)) : None },
            Behavior = Behavior.None with { Part = new Part.Press(_ => bound.Write(EditPhase.Commit, day.Dated(held, shown.PlusMonths(sign)))) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    // --- [VALUES]

    private static Fin<TDate> Parsed<TDate>(IPattern<TDate> pattern, string typed) where TDate : notnull {
        ParseResult<TDate> result = pattern.Parse(typed);
        return result.Success ? FinSucc(result.Value) : Fault.Of(UIReason.Unreadable, typed, inner: Error.New(result.Exception));
    }

    private static double Seconds(NodaTime.LocalDate date) => date.WithCalendar(NodaTime.CalendarSystem.Iso).ToDateOnly().DayNumber * (double)NodaTime.NodaConstants.SecondsPerDay;

    private static NodaTime.LocalDate Placed(NodaTime.LocalDate held, double seconds)
        => NodaTime.LocalDate.FromDateOnly(DateOnly.FromDayNumber((int)double.Floor(seconds / NodaTime.NodaConstants.SecondsPerDay))).WithCalendar(held.Calendar);

    private static Fin<NodaTime.DateInterval> Spanned(NodaTime.LocalDate start, NodaTime.LocalDate end)
        => Try.lift(() => new NodaTime.DateInterval(start, end)).Run().MapFail(_ => Fault.Of(UIReason.Order, (start, end)));

    private static NodaTime.CalendarSystem Calendar(Calendar calendar)
        => calendar switch {
            PersianCalendar => NodaTime.CalendarSystem.PersianAstronomical,
            HijriCalendar => NodaTime.CalendarSystem.IslamicBcl,
            UmAlQuraCalendar => NodaTime.CalendarSystem.UmAlQura,
            HebrewCalendar => NodaTime.CalendarSystem.HebrewCivil,
            JulianCalendar => NodaTime.CalendarSystem.Julian,
            _ => NodaTime.CalendarSystem.Gregorian,
        };
}
