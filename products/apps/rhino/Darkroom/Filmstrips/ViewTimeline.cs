using System.Globalization;
using System.Numerics;
using Darkroom.Queue;
using NodaTime;
using NodaTime.Text;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Traversals;

namespace Darkroom.Filmstrips;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ViewTimeline {
    private const float Height = 30f;
    private const float Needle = 8f;

    internal static View Of(Workspace workspace, RunTimeline timeline, Seq<(QueuedRender Item, float Start, float End)> spans, Key key,
        Snapshot<Workspace> snapshot, Option<Key> active, bool working, Option<AnimationSeries> completed) {
        HashMap<Guid, RunTimeline.Row> rows = toHashMap(timeline.Rows.Map(static row => (row.Entry.Id, row)));
        Seq<(RunTimeline.Row Row, float Start, float End)> timed = spans.Choose(span => rows.Find(span.Item.Id).Map(row => (row, span.Start, span.End))).Strict();
        return timed.IsEmpty ? new View.Layers()
            : working ? Progress(workspace, timeline, timed, snapshot.Format.Culture)
            : completed.Map<View>(series => FrameTrack(series, Property.Of(static (Workspace state) => state.View.Moment).In(snapshot), key, snapshot.Format.Culture))
                .IfNone(() => Estimates(workspace, timeline, timed, key, snapshot.Format.Culture, snapshot.Hovered || active));
    }

    internal static View Clock(RunTimeline timeline, DateTimeZone zone, CultureInfo culture, Option<Func<float, float>> projection = default)
        => timeline.Opens.Map<View>(start => new ClockAxis(start, zone, at => Wording.FormatClock(at, zone, culture)) {
            Measured = timeline.Started.Map(_ => timeline.CompletedAt.IfNone(timeline.Now)),
            Expected = timeline.Finish,
            Project = projection.IfNone(static value => value),
            Width = Sizing.Fill,
            Height = PanelInterface.Fixed(Height - Needle),
        }).IfNone(static () => new View.Layers());

    internal static bool Excluded(Workspace workspace, QueuedRender entry)
        => !entry.Active || workspace.Run.Skipped(entry.Id).IsSome || workspace.Run.Missing(entry.Id).IsSome;

    private static View.Flex Progress(Workspace workspace, RunTimeline timeline, Seq<(RunTimeline.Row Row, float Start, float End)> spans, CultureInfo culture) {
        float width = spans[^1].End;
        Seq<Positioned> bars = spans.Bind(span => {
            Fraction share = Fraction.Clamped(span.Row.Share);
            Positioned bar = new(new Vector2(span.Start / width, 0.375f), QueueSession.Bar(workspace, span.Row, Sizing.Fill, share, workspace.Run.Rendering)) {
                Span = new Vector2((span.End - span.Start) / width, 0.25f),
            };
            return span.Row.Active
                ? Seq(bar, new Positioned(new Vector2(float.Lerp(span.Start, span.End, (float)share) / width, 0.5f), new View.Layers {
                    Width = PanelInterface.Fixed(Needle), Height = PanelInterface.Fixed(Needle),
                    Style = new(StyleRole.Accent) { Rules = new([(StyleRole.Accent, new ViewStyle { Shape = new Shape.Capsule() })]) },
                }) { Align = UnitPoint.Center })
                : Seq(bar);
        });
        return new View.Flex(PhysicalAxis.Vertical,
            new View.Plotted(PlotPlane.Cartesian.Unit, bars) { Width = Sizing.Fill, Height = PanelInterface.Fixed(Needle) },
            Clock(timeline, DarkroomPlugIn.Zone, culture, Some(Placement(timeline, spans)))) { Gap = Gap.Row };
    }

    private static Func<float, float> Placement(RunTimeline timeline, Seq<(RunTimeline.Row Row, float Start, float End)> spans) {
        Seq<(float Start, float End, float Time)> timed = spans.Map(span => (span.Start, span.End, Time: timeline.Span(span.Row)))
            .Filter(static span => span.Time is > 0f and < float.PositiveInfinity).Strict();
        Seq<(float Start, float End, float Time, float At)> travel = timed.Offsets(0f, static (at, span) => at + span.Time, static (span, at) => (span.Start, span.End, span.Time, At: at)).Strict();
        float total = travel.Last.Map(static span => span.At + span.Time).IfNone(0f);
        return share => travel.Find(span => share * total <= span.At + span.Time)
            .Map(span => float.Lerp(span.Start, span.End, float.Clamp((share * total - span.At) / span.Time, 0f, 1f)) / spans[^1].End)
            .IfNone(share);
    }

    private static View.Adaptive FrameTrack(AnimationSeries series, Bound<int> moment, Key frames, CultureInfo culture) {
        SequenceDomain.Sampled domain = SequenceDomain.Sampled.Validated(series.Count, centered: true).ThrowIfFail();
        SequenceCoordinates<int> taken = domain.Indices<int>();
        int index = taken.ValueAt(moment.Value.IfNone(0));
        Option<string> time = series.Sun.Bind(window => window.Frames.At(index))
            .Map(at => LocalTimePattern.Create("HH:mm", culture).Format(at.TimeOfDay));
        return new View.Adaptive(context => {
            float width = float.IsFinite(context.Width) ? context.Width : context.Theme.Control;
            int points = int.Clamp(int.CreateSaturating(width / 3f), 1, series.Count);
            Seq<int> samples = toSeq(Range(0, points)).Map(slot => int.CreateChecked((long)slot * series.Count / points))
                .Add(series.Count - 1).Add(index).Distinct().Strict();
            return Track(frames, domain.ToAxis().ThrowIfFail(),
                samples.Map(value => ((Key)new Key.Ordinal((uint)value),
                    (Cue)taken.PointAt(value, value <= index ? StyleRole.Accent : StyleRole.Well),
                    (View)new View.Layers { Width = PanelInterface.Fixed(float.Max(1f, width / points - 2f)), Height = PanelInterface.Fixed(2f) }))) with {
                Domain = Some<SequenceDomain>(domain),
                Playhead = taken.Playhead(moment),
                Ends = Some((time.IfNone(() => Wording.Write(culture, "Strip.Views")),
                    Wording.Write(culture, "Run.RowFrame", ("current", index + 1), ("total", series.Count)))),
            };
        });
    }

    private static View Estimates(Workspace workspace, RunTimeline timeline, Seq<(RunTimeline.Row Row, float Start, float End)> spans, Key frames, CultureInfo culture, Option<Key> hover) {
        bool overview = spans.Count > 12;
        Option<Key> chosen = hover.Filter(key => spans.Exists(span => Item.KeyOf(span.Row.Entry.Id) == key)) || workspace.View.Entry.Map(static value => Item.KeyOf(value));
        Option<Guid> selected = chosen.Bind(static key => PanelInterface.IdOf(key).ToOption());
        Seq<(Key Key, Cue Cue, View Face)> bars = spans.Map(span => {
            QueuedRender entry = span.Row.Entry;
            Key key = Item.KeyOf(entry.Id);
            bool away = Excluded(workspace, entry);
            Option<string> label = away ? Some(Wording.Write(culture, entry.Active ? "Views.LeftOut" : "Views.Off")) : span.Row.Duration.Map(time => Wording.FormatSpan(time, culture));
            Sizing width = PanelInterface.Fixed(span.End - span.Start);
            View bar = QueueSession.Bar(workspace, span.Row, width, away ? Fraction.MinValue : Fraction.MaxValue, selected) with { Height = PanelInterface.Fixed(2f) };
            return (key, (Cue)new Cue.Clip(AxisRange.Validated(span.Start, span.End).ThrowIfFail()), (View)new View.Flex(PhysicalAxis.Vertical, Seq(bar)
                + label.Filter(_ => !overview || chosen == Some(key)).Map<View>(text => new View.Fitted(
                    new View.Text(text) { Role = chosen == Some(key) ? TypeRole.Value : TypeRole.Note, MaxLines = 1 }, new View.Layers())).ToSeq()) {
                Width = width, Height = PanelInterface.Fixed(Height),
                Align = UnitPoint.Top, Gap = Gap.Inner,
            });
        }).Strict();
        return Track(frames, AxisRange.Validated(0f, spans[^1].End).ThrowIfFail(), bars) with {
            Chosen = Some(Bound.ReadOnly<Selection>(frames, "", new Selection.One(chosen))),
            Ends = overview ? Some((
                Wording.Write(culture, "Views.Count", ("total", spans.Count), ("chosen", spans.Count(span => !Excluded(workspace, span.Row.Entry)))),
                timeline.Duration.Map(time => Wording.FormatSpan(time, culture)).IfNone(() => Wording.Write(culture, "Queue.NoTime")))) : None,
        };
    }

    private static Timeline<(Key Key, Cue Cue, View Face)> Track(Key frames, Axis axis, Seq<(Key Key, Cue Cue, View Face)> items)
        => new(frames, "", new PlotPlane.Track(PhysicalAxis.Horizontal, axis), items,
            static item => item.Key, static item => item.Cue) {
            TrackHeight = new StyleLength(Height),
            Guides = [],
            Face = Some<Func<(Key Key, Cue Cue, View Face), View>>(static item => item.Face),
        };
}
