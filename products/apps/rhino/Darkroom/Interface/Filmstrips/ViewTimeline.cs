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

internal static class ViewTimeline {
    private const float Height = 30f;
    private const float Needle = 8f;

    internal static View Of(DarkroomState room, Seq<(QueuedRender Item, float Start, float End)> spans, Key key,
        Snapshot<DarkroomState> snapshot, Option<Key> active, bool working, Option<AnimationSeries> completed)
        => spans.Last.Map(last => working ? (View)Progress(room, spans, snapshot.Format.Culture)
            : completed.Map(series => FrameTrack(series, Property.Of(static (DarkroomState state) => state.View.Moment).In(snapshot), key, snapshot.Format.Culture, last.End))
                .IfNone(() => Estimates(room, spans, key, snapshot.Format.Culture, snapshot.Hovered || active)))
            .IfNone(static () => new View.Layers());

    private static View.Flex Progress(DarkroomState room, Seq<(QueuedRender Item, float Start, float End)> spans, CultureInfo culture) {
        RunReading run = room.Run;
        float width = spans[^1].End;
        PlotPlane.Cartesian plane = PlotPlane.Cartesian.Unit;
        Seq<Pinned> bars = spans.Bind(span => {
            Fraction share = run.TakeOf(span.Item.Id).Map(take => Fraction.Clamped((float)take.Frames.Count / span.Item.Frames)).IfNone(Fraction.MinValue);
            Pinned bar = new(new Vector2(span.Start / width, 0.375f), QueueSession.Bar(room, span.Item, Sizing.Fill, share, run.Rendering)) {
                Span = new Vector2((span.End - span.Start) / width, 0.25f),
            };
            return run.Rendering == Some(span.Item.Id)
                ? Seq(bar, new Pinned(new Vector2(float.Lerp(span.Start, span.End, (float)share) / width, 0.5f), new View.Layers {
                    BoxSizing = new BoxSizing(DarkroomInterface.Fixed(Needle), DarkroomInterface.Fixed(Needle)),
                    Style = new(StyleRole.Accent) { Rules = new([(StyleRole.Accent, new ViewStyle { Shape = new Shape.Capsule() })]) },
                }) { Align = UnitPoint.Center })
                : Seq(bar);
        });
        Option<Instant> start = run.Work.Bind(static item => item.Checkpoint).Map(static progress => progress.Started);
        Option<Instant> finish = run.Estimate.Bind(static estimate => estimate.Prediction).Map(static prediction => prediction.Finish);
        DateTimeZone zone = DarkroomPlugIn.Zone;
        Pinned Label(Instant instant, float x, UnitPoint align)
            => new(new Vector2(x, 0.5f), new View.Text(DarkroomWords.FormatClock(instant, zone, culture)) { Role = TypeRole.Note }) { Align = align };
        Seq<Pinned> hours = (from first in start
                             from last in finish
                             where last > first
                             from domain in AxisRange.Validated(0f, (float)(last - first).TotalSeconds).ToOption()
                             from clock in Axis.Time.Validated(domain, first, zone).ToOption()
                             let space = 60f / width
                             select clock.Ticks(space).Filter(tick => tick.Major && tick.Value / domain.Span > space && tick.Value / domain.Span < 1f - space)
                                 .Map(tick => Label(first + NodaTime.Duration.FromSeconds(tick.Value), tick.Value / domain.Span, UnitPoint.Center))).IfNone([]);
        return new View.Flex(PhysicalAxis.Vertical,
            new View.Plotted(plane, bars) { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(Needle)) },
            new View.Plotted(plane, [
                .. start.Map(first => Label(first, 0f, UnitPoint.Leading)).ToSeq(),
                .. hours,
                .. finish.Map(last => Label(last, 1f, UnitPoint.Trailing)).ToSeq(),
            ]) { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(Height - Needle)) }) { Gap = Gap.Row };
    }

    private static View FrameTrack(AnimationSeries series, Bound<int> moment, Key frames, CultureInfo culture, float width) {
        AxisRange domain = AxisRange.Validated(-0.5f, series.Count - 0.5f).ThrowIfFail();
        int index = int.Clamp(moment.Value.IfNone(0), 0, series.Count - 1);
        Option<string> time = series.Sun.Bind(window => window.Frames.At(index))
            .Map(at => LocalTimePattern.Create("HH:mm", culture).Format(at.TimeOfDay));
        return Track(frames, new Axis.Linear(domain) { Notation = new Notation.Number(0) },
            toSeq(Range(0, series.Count)).Map(value => ((Key)new Key.Ordinal((uint)value),
                (Cue)new Cue.Point(value) { Role = value <= index ? StyleRole.Accent : StyleRole.Well },
                (View)new View.Layers { BoxSizing = new BoxSizing(DarkroomInterface.Fixed(float.Max(1f, width / series.Count - 2f)), DarkroomInterface.Fixed(2f)) }))) with {
            Playhead = Some(moment.Focused(static value => Some((float)value), (_, moved) =>
                int.Clamp(int.CreateSaturating(float.Round(moved, MidpointRounding.AwayFromZero)), 0, series.Count - 1))),
            Ends = Some((time.IfNone(() => DarkroomWords.Write(culture, "Strip.Views")),
                DarkroomWords.Write(culture, "Run.RowFrame", ("current", index + 1), ("total", series.Count)))),
        };
    }

    internal static bool Excluded(DarkroomState room, QueuedRender entry)
        => !entry.Active || room.View.LeftOut.Contains(entry.Id) || room.Run.Skipped(entry.Id).IsSome || room.Run.Missing(entry.Id).IsSome;

    private static View Estimates(DarkroomState room, Seq<(QueuedRender Item, float Start, float End)> spans, Key frames, CultureInfo culture, Option<Key> hover) {
        bool overview = spans.Count > 12;
        AxisRange domain = AxisRange.Validated(0f, spans[^1].End).ThrowIfFail();
        Option<Key> chosen = hover.Filter(key => spans.Exists(span => DarkroomInterface.KeyOf(span.Item.Id) == key)) || room.View.Entry.Map(DarkroomInterface.KeyOf);
        Seq<(QueuedRender Item, Key Key, Option<NodaTime.Duration> Time, bool Away, AxisRange Span)> timings = spans.Map(span => (
            span.Item, Key: DarkroomInterface.KeyOf(span.Item.Id),
            Time: room.Run.Time(span.Item),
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
        string total = included.ForAll(static time => time.IsSome)
            ? DarkroomWords.FormatSpan(included.Choose(identity).Fold(NodaTime.Duration.Zero, static (sum, span) => sum + span), culture)
            : DarkroomWords.Write(culture, "Night.NoTime");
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
