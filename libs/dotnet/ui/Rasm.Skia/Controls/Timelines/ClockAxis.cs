using System.Numerics;
using NodaTime;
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
            select (axis, end)).Match<View>(Some: pair => Draw(context, pair.axis, pair.end), None: () => new Text(Clock(Start)) { Role = TypeRole.Note });

    private Plotted Draw(BuildContext context, Axis.Time axis, Instant end) {
        LocalDate today = Start.InZone(Zone).Date;
        float width = float.IsFinite(context.Width) ? float.Max(1f, context.Width) : context.Theme.Control;
        float height = context.Height is > 0f and < float.PositiveInfinity and var offered ? offered : context.Theme.Control;
        float beat = context.Length(StyleRole.Tick, LengthProperty.Gap);
        float thickness = float.Min(context.Theme.Stem, height);
        float baseline = float.Min(beat, (height - thickness) / 2f) / height;
        float caption = float.Min(1f, (1f + baseline + (thickness + beat) / height) / 2f);
        float labelWidth = float.Max(context.Measure(Text(Start)).Width, context.Measure(Text(end)).Width);
        float spacing = float.Min(0.5f, (labelWidth + context.Theme.Control) / width);
        float measured = Measured.Map(at => float.Clamp(axis.At(at) / axis.Domain.Span, 0f, 1f)).IfNone(0f);
        float start = Project(0f);
        float finish = Project(1f);
        float boundary = Project(measured);
        Seq<Positioned> hours = axis.Ticks(spacing).Filter(static tick => tick.Major)
            .Map(tick => (Time: axis.Moment(tick.Value), X: Project(tick.Value / axis.Domain.Span)))
            .Filter(tick => Inside(tick.X) && float.Abs(boundary - tick.X) > spacing)
            .Map(tick => Label(tick.Time, tick.X, UnitPoint.Center));
        return new Plotted(PlotPlane.Cartesian.Unit, [
            .. boundary > start ? Seq(Rail(start, boundary, StyleRole.Accent, [])) : [],
            .. Expected.IsSome && boundary < finish ? Seq(Rail(boundary, finish, StyleRole.Well,
                PathEffect.Dash.Validated([beat, beat]).ToOption().Map(static dash => Seq<PathEffect>(dash)).ToSeq())) : [],
            Label(Start, start, UnitPoint.Leading),
            .. hours,
            .. Measured.Filter(_ => Inside(boundary)).Map(at => Label(at, boundary, UnitPoint.Center)).ToSeq(),
            Label(end, finish, UnitPoint.Trailing),
        ]);

        bool Inside(float x) => x > start + spacing && x < finish - spacing;

        Positioned Label(Instant instant, float x, UnitPoint align) => new(new Vector2(x, caption), Text(instant)) { Align = align };

        Text Text(Instant instant) {
            ZonedDateTime local = instant.InZone(Zone);
            string day = local.Date == today ? "" : local.Date.ToString(context.Format.Culture.DateTimeFormat.MonthDayPattern, context.Format.Culture) + " ";
            string offset = Zone.MapLocal(local.LocalDateTime).Count is 2 ? $" {local.Offset.ToString("g", context.Format.Culture)}" : "";
            return new Text(day + Clock(instant) + offset) { Role = TypeRole.Note, MaxLines = 1 };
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
