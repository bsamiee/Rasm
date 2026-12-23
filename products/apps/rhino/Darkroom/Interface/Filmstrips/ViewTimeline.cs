using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Darkroom.Interface.Views;
using System.Globalization;
using System.Numerics;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime.Text;
using NodaTime;
using Rasm.Skia.Controls.Sequences;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia;

namespace Darkroom.Interface.Filmstrips;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ViewTimeline {
    private const float Height = 30f;
    private const float Needle = 8f;

    internal static View Of(DarkroomState room, RunTimeline timeline, Seq<(QueuedRender Item, float Start, float End)> spans, Key key,
        Snapshot<DarkroomState> snapshot, Option<Key> active, bool working, Option<AnimationSeries> completed)
        => spans.Last.Map(last => working ? Progress(room, timeline, spans, snapshot.Format.Culture, last.End)
            : completed.Map<View>(series => FrameTrack(series, Property.Of(static (DarkroomState state) => state.View.Moment).In(snapshot), key, snapshot.Format.Culture))
                .IfNone(() => Estimates(room, timeline, spans, key, snapshot.Format.Culture, snapshot.Hovered || active)))
            .IfNone(static () => new View.Layers());

    private static View.Flex Progress(DarkroomState room, RunTimeline timeline, Seq<(QueuedRender Item, float Start, float End)> spans,
        CultureInfo culture, float width) {
        HashMap<Guid, RunTimeline.Row> rows = toHashMap(timeline.Rows.Map(static row => (row.Entry.Id, row)));
        Seq<Pinned> bars = spans.Bind(span => rows.Find(span.Item.Id).Map(row => {
            Fraction share = Fraction.Clamped(row.Share);
            Pinned bar = new(new Vector2(span.Start / width, 0.375f), QueueSession.Bar(room, span.Item, Sizing.Fill, share, room.Run.Rendering)) {
                Span = new Vector2((span.End - span.Start) / width, 0.25f),
            };
            return row.Active
                ? Seq(bar, new Pinned(new Vector2(float.Lerp(span.Start, span.End, (float)share) / width, 0.5f), new View.Layers {
                    BoxSizing = new BoxSizing(DarkroomInterface.Fixed(Needle), DarkroomInterface.Fixed(Needle)),
                    Style = new(StyleRole.Accent) { Rules = new([(StyleRole.Accent, new ViewStyle { Shape = new Shape.Capsule() })]) },
                }) { Align = UnitPoint.Center })
                : Seq(bar);
        }).IfNone([]));
        return new View.Flex(PhysicalAxis.Vertical,
            new View.Plotted(PlotPlane.Cartesian.Unit, bars) { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(Needle)) },
            Clock(timeline, DarkroomPlugIn.Zone, culture, Some(Placement(timeline, spans, width)))) { Gap = Gap.Row };
    }

    private static Func<float, float> Placement(RunTimeline timeline, Seq<(QueuedRender Item, float Start, float End)> spans, float width) {
        HashMap<Guid, float> durations = toHashMap(timeline.Rows.Map(row => (row.Entry.Id, timeline.Span(row))));
        Seq<(float Start, float End, float At, float Time)> travel = spans.Fold(
            (End: 0f, Timed: Seq<(float Start, float End, float At, float Time)>()), (state, span) => {
                float time = durations.Find(span.Item.Id).Filter(static value => value is > 0f and < float.PositiveInfinity).IfNone(0f);
                return time > 0f ? (state.End + time, state.Timed.Add((span.Start, span.End, state.End, time))) : state;
            }).Timed;
        float total = travel.Last.Map(static span => span.At + span.Time).IfNone(0f);
        return share => travel.Find(span => share * total <= span.At + span.Time)
            .Map(span => float.Lerp(span.Start, span.End, float.Clamp((share * total - span.At) / span.Time, 0f, 1f)) / width)
            .IfNone(share);
    }

    internal static View Clock(RunTimeline timeline, DateTimeZone zone, CultureInfo culture, Option<Func<float, float>> projection = default) {
        Option<Instant> start = timeline.Opens;
        Option<Instant> end = timeline.Finish || timeline.Started.Map(_ => timeline.Now);
        return (from first in start
                from last in end
                where last > first
                select (View)new View.Adaptive(context => {
                    AxisRange domain = AxisRange.Validated(0f, (float)(last - first).TotalSeconds).ThrowIfFail();
                    Axis.Time axis = Axis.Time.Validated(domain, first, zone).ThrowIfFail();
                    float width = float.IsFinite(context.Width) ? float.Max(1f, context.Width) : context.Theme.Control;
                    float labelWidth = context.Measure(new View.Text(DarkroomWords.FormatClock(last, zone, culture)) { Role = TypeRole.Note }).Width;
                    float spacing = float.Min(0.5f, (labelWidth + context.Theme.Control) / width);
                    Option<float> actual = timeline.Started.Map(_ => (float)((timeline.CompletedAt.IfNone(timeline.Now) - first).TotalSeconds / domain.Span));
                    Func<float, float> placed = projection.IfNone(static value => value);
                    Pinned Label(Instant instant, float x, UnitPoint align) {
                        ZonedDateTime local = instant.InZone(zone);
                        string clock = DarkroomWords.FormatClock(instant, zone, culture);
                        string day = local.Date == first.InZone(zone).Date ? "" : local.Date.ToString("MMM d", culture) + " ";
                        string offset = zone.MapLocal(local.LocalDateTime).Count is 2 ? $" {local.Offset.ToString("g", culture)}" : "";
                        return new(new Vector2(placed(x), 0.65f), new View.Text(day + clock + offset) { Role = TypeRole.Note, MaxLines = 1 }) { Align = align };
                    }

                    Pinned Stroke(float x, float width, StyleRole role) => new(new Vector2(placed(x), 0.1f), new View.Layers { Style = new(role) }) {
                        Span = new Vector2(float.Max(0f, placed(float.Min(1f, x + width)) - placed(x)), 0.08f),
                    };
                    float measured = float.Clamp(actual.IfNone(0f), 0f, 1f);
                    Seq<Pinned> forecast = timeline.Finish.Exists(at => timeline.CompletedAt != Some(at)) && measured < 1f
                        ? toSeq(Range(0, int.Max(1, int.CreateSaturating(width * (1f - measured) / 8f))))
                            .Map(index => measured + index * 8f / width)
                            .Filter(x => x < 1f).Map(x => Stroke(x, float.Min(1f - x, 4f / width), StyleRole.Well))
                        : [];
                    Seq<Pinned> hours = axis.Ticks(spacing).Filter(tick => tick.Major && tick.Value / domain.Span > spacing
                            && tick.Value / domain.Span < 1f - spacing && actual.ForAll(x => float.Abs(x - tick.Value / domain.Span) > spacing))
                        .Map(tick => Label(first + NodaTime.Duration.FromSeconds(tick.Value), tick.Value / domain.Span, UnitPoint.Center));
                    return new View.Plotted(PlotPlane.Cartesian.Unit, [
                        .. Conversions.Present(measured > 0f, Stroke(0f, measured, StyleRole.Accent)).ToSeq(),
                        .. forecast,
                        Label(first, 0f, UnitPoint.Leading),
                        .. hours,
                        .. actual.Filter(x => timeline.CompletedAt.IsNone && x > spacing && x < 1f - spacing)
                            .Map(x => Label(timeline.Now, x, UnitPoint.Center)).ToSeq(),
                        Label(last, 1f, UnitPoint.Trailing),
                    ]) { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(Height - Needle)) };
                })).IfNone(() => start.Map<View>(at => new View.Text(DarkroomWords.FormatClock(at, zone, culture)) { Role = TypeRole.Note })
                    .IfNone(static () => new View.Layers()));
    }

    private static View.Adaptive FrameTrack(AnimationSeries series, Bound<int> moment, Key frames, CultureInfo culture) {
        AxisRange domain = AxisRange.Validated(-0.5f, series.Count - 0.5f).ThrowIfFail();
        int index = int.Clamp(moment.Value.IfNone(0), 0, series.Count - 1);
        Option<string> time = series.Sun.Bind(window => window.Frames.At(index))
            .Map(at => LocalTimePattern.Create("HH:mm", culture).Format(at.TimeOfDay));
        return new View.Adaptive(context => {
            float width = float.IsFinite(context.Width) ? context.Width : context.Theme.Control;
            int points = int.Clamp(int.CreateSaturating(width / 3f), 1, series.Count);
            Seq<int> samples = toSeq(Range(0, points)).Map(slot => int.CreateChecked((long)slot * series.Count / points))
                .Add(series.Count - 1).Add(index).Distinct().Strict();
            return Track(frames, new Axis.Linear(domain) { Notation = new Notation.Number(0) },
                samples.Map(value => ((Key)new Key.Ordinal((uint)value),
                    (Cue)new Cue.Point(value) { Role = value <= index ? StyleRole.Accent : StyleRole.Well },
                    (View)new View.Layers { BoxSizing = new BoxSizing(DarkroomInterface.Fixed(float.Max(1f, width / points - 2f)), DarkroomInterface.Fixed(2f)) }))) with {
                Playhead = Some(moment.Focused(static value => Some((float)value), (_, moved) =>
                    int.Clamp(int.CreateSaturating(float.Round(moved, MidpointRounding.AwayFromZero)), 0, series.Count - 1))),
                Ends = Some((time.IfNone(() => DarkroomWords.Write(culture, "Strip.Views")),
                    DarkroomWords.Write(culture, "Run.RowFrame", ("current", index + 1), ("total", series.Count)))),
            };
        });
    }

    internal static bool Excluded(DarkroomState room, QueuedRender entry)
        => !entry.Active || room.Run.Skipped(entry.Id).IsSome || room.Run.Missing(entry.Id).IsSome;

    private static View Estimates(DarkroomState room, RunTimeline timeline, Seq<(QueuedRender Item, float Start, float End)> spans, Key frames, CultureInfo culture, Option<Key> hover) {
        bool overview = spans.Count > 12;
        AxisRange domain = AxisRange.Validated(0f, spans[^1].End).ThrowIfFail();
        Option<Key> chosen = hover.Filter(key => spans.Exists(span => DarkroomInterface.KeyOf(span.Item.Id) == key)) || room.View.Entry.Map(DarkroomInterface.KeyOf);
        HashMap<Guid, RunTimeline.Row> rows = toHashMap(timeline.Rows.Map(static row => (row.Entry.Id, row)));
        Seq<(QueuedRender Item, Key Key, Option<NodaTime.Duration> Time, bool Away, AxisRange Span)> timings = spans.Map(span => (
            span.Item, Key: DarkroomInterface.KeyOf(span.Item.Id),
            Time: rows.Find(span.Item.Id).Bind(static row => row.Duration),
            Away: Excluded(room, span.Item),
            Span: AxisRange.Validated(span.Start, span.End).ThrowIfFail())).Strict();
        Option<Guid> selected = chosen.Bind(static key => DarkroomInterface.IdOf(key).ToOption());
        Seq<(Key Key, Cue Cue, View Face)> bars = timings.Map(row => {
            Option<string> label = !row.Item.Active ? Some(DarkroomWords.Write(culture, "Views.Off"))
                : row.Away ? Some(DarkroomWords.Write(culture, "Views.LeftOut"))
                : row.Time.Map(time => DarkroomWords.FormatSpan(time, culture));
            Sizing width = DarkroomInterface.Fixed(row.Span.Span);
            View bar = QueueSession.Bar(room, row.Item, width, row.Away ? Fraction.MinValue : Fraction.MaxValue, selected) with {
                BoxSizing = new BoxSizing(width, DarkroomInterface.Fixed(2f)),
            };
            View face = new View.Flex(PhysicalAxis.Vertical, Seq(bar)
                + label.Filter(_ => !overview || chosen == Some(row.Key)).Map<View>(text => new View.Fitted(
                    new View.Text(text) { Role = chosen == Some(row.Key) ? TypeRole.Value : TypeRole.Note, MaxLines = 1 }, new View.Layers())).ToSeq()) {
                BoxSizing = new BoxSizing(width, DarkroomInterface.Fixed(Height)),
                Align = UnitPoint.Top, Gap = Gap.Inner,
            };
            return (row.Key, (Cue)new Cue.Clip(row.Span), face);
        });
        Seq<Option<NodaTime.Duration>> included = timings.Filter(static row => !row.Away).Map(static row => row.Time).Strict();
        string total = timeline.Duration.Map(time => DarkroomWords.FormatSpan(time, culture))
            .IfNone(() => DarkroomWords.Write(culture, "Night.NoTime"));
        return Track(frames, new Axis.Linear(domain), bars) with {
            Chosen = Some(Bound.ReadOnly<Selection>(frames, "", new Selection.One(chosen))),
            Ends = overview ? Some((
                DarkroomWords.Write(culture, "Views.Count", ("total", spans.Count), ("tonight", included.Count)), total)) : None,
        };
    }

    private static Timeline<(Key Key, Cue Cue, View Face)> Track(Key frames, Axis axis, Seq<(Key Key, Cue Cue, View Face)> items)
        => Timeline.ReadOnly(frames, "", new PlotPlane.Track(PhysicalAxis.Horizontal, axis), items,
            static item => item.Key, static item => item.Cue) with {
            TrackHeight = new Metric.Points(Height),
            Guides = [],
            Face = Some<Func<(Key Key, Cue Cue, View Face), View>>(static item => item.Face),
        };
}
