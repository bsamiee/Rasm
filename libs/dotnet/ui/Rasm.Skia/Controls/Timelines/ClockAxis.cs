using System.Numerics;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Timelines;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ClockAxis(Instant Start, DateTimeZone Zone, Func<Instant, string> Clock) : View.Component {
    public Option<Instant> Measured { get; init; }
    public Option<Instant> Expected { get; init; }
    public Func<float, float> Project { get; init; } = static value => value;

    public override View Build(BuildContext context)
        => (from end in Expected.Filter(finish => Measured.ForAll(at => at <= finish)) || Measured
            where end > Start
            from range in AxisRange.Validated(0f, (float)(end - Start).TotalSeconds).ToOption()
            from axis in Axis.Time.Validated(range, Start, Zone).ToOption()
            select (axis, end)).Match<View>(Some: pair => Draw(context, pair.axis.In(context.Format.Culture), pair.end),
                None: () => new Text(context.Format.Culture.WithDigits(Clock(Start))) { Role = TypeRole.Note });

    private Plotted Draw(BuildContext context, Axis.Time axis, Instant end) {
        CalendarSystem calendar = axis.Calendar.IfNone(CalendarSystem.Iso);
        LocalDate today = Start.InZone(Zone, calendar).Date;
        float width = float.IsFinite(context.Width) ? float.Max(1f, context.Width) : context.Theme.Control;
        float height = context.Height is > 0f and < float.PositiveInfinity and var offered ? offered : context.Theme.Control;
        float beat = context.Length(StyleRole.Tick, LengthProperty.Gap);
        float thickness = float.Min(context.Theme.Stem, height);
        float baseline = float.Min(beat, (height - thickness) / 2f) / height;
        float caption = float.Min(1f, (1f + baseline + (thickness + beat) / height) / 2f);
        float start = Project(0f);
        float finish = Project(1f);
        Positioned first = Label(Start, start, start <= finish ? UnitPoint.Leading : UnitPoint.Trailing);
        Positioned last = Label(end, finish, start <= finish ? UnitPoint.Trailing : UnitPoint.Leading);
        float firstWidth = context.Measure(first.View).Width / width;
        float lastWidth = context.Measure(last.View).Width / width;
        float spacing = float.Min(0.5f, float.Max(firstWidth, lastWidth) + context.Theme.Control / width);
        float boundary = Measured.Map(at => Project(float.Clamp(axis.At(at) / axis.Domain.Span, 0f, 1f))).IfNone(start);
        float gap = beat / width;
        Option<(Positioned Label, float Radius)> current = Measured.Bind(at => Inside(at, boundary));
        Seq<Positioned> hours = axis.Ticks(spacing).Filter(static tick => tick.Major)
            .Choose(tick => Inside(axis.Moment(tick.Value), Project(tick.Value / axis.Domain.Span)))
            .Filter(tick => current.ForAll(held => Apart(held, tick)))
            .Fold(Seq<(Positioned Label, float Radius)>(), (kept, tick) => kept.Last.ForAll(previous => Apart(previous, tick)) ? kept.Add(tick) : kept)
            .Map(static tick => tick.Label);
        return new Plotted(PlotPlane.Cartesian.Unit, [
            .. boundary != start ? Seq(Rail(start, boundary, StyleRole.Accent, [])) : [],
            .. Expected.IsSome && boundary != finish ? Seq(Rail(boundary, finish, StyleRole.Well,
                PathEffect.Dash.Validated([beat, beat]).ToOption().Map(static dash => Seq<PathEffect>(dash)).ToSeq())) : [],
            first,
            .. hours,
            .. current.Map(static held => held.Label).ToSeq(),
            last,
        ]);

        bool Apart((Positioned Label, float Radius) a, (Positioned Label, float Radius) b)
            => float.Abs(a.Label.At.X - b.Label.At.X) > a.Radius + b.Radius + gap;

        Option<(Positioned Label, float Radius)> Inside(Instant instant, float x)
            => from at in Some(x)
               where at > float.Min(start, finish) && at < float.Max(start, finish)
               let label = Label(instant, at, UnitPoint.Center)
               let radius = context.Measure(label.View).Width / (2f * width)
               where float.Abs(start - at) > firstWidth + radius + gap && float.Abs(finish - at) > lastWidth + radius + gap
               select (label, radius);

        Positioned Label(Instant instant, float x, UnitPoint align) {
            ZonedDateTime local = instant.InZone(Zone, calendar);
            string day = local.Date == today ? "" : local.Date.ToString(context.Format.Culture.DateTimeFormat.MonthDayPattern, context.Format.Culture) + " ";
            string offset = Zone.MapLocal(local.LocalDateTime).Count is 2 ? $" {local.Offset.ToString("g", context.Format.Culture)}" : "";
            return new(new Vector2(x, caption), new Text(context.Format.Culture.WithDigits(day + Clock(instant) + offset)) { Role = TypeRole.Note, MaxLines = 1 }) { Align = align };
        }

        Positioned Rail(float from, float to, StyleRole role, Seq<Seq<PathEffect>> patterns)
            => new Mark(new Figure.Path([new Vector2(from, baseline), new Vector2(to, baseline)])) {
                Inspect = false,
                Style = ElementStyle.Styled(StyleRole.Line, ViewStyle.Unpainted with {
                    Strokes = context.Sheet.Resolve(role).Fills.Map(fills => fills.Map(fill => new Stroke(fill) { Width = new StyleLength(thickness), Patterns = patterns })),
                }),
            };
    }
}
