using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TrackSegment(Key Key, string Label, float Weight) {
    public Option<string> Value { get; init; }
    public Option<string> Help { get; init; }
    public Option<ColorValue> Color { get; init; }
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
}

public sealed record SegmentTrack(Seq<TrackSegment> Segments) : View.Component {
    public PhysicalAxis Along { get; init; } = PhysicalAxis.Horizontal;
    public Option<Seq<float>> Boundaries { get; init; }
    public Option<string> Label { get; init; }
    public bool ShowCaptions { get; init; } = true;

    public override View Drawn(Context context) {
        ValueTrack track = new ValueTrack.Line(Along);
        TrackPartition partition = Boundaries.Filter(edges => edges.Count == Segments.Count + 1).Map(TrackPartition.FromEdges)
            .IfNone(() => TrackPartition.FromWidths(Segments.Map(static segment => segment.Weight)));
        Seq<(TrackSegment Segment, float Start, float End, Fraction Share)> segments = Segments.Zip(partition.Spans,
            static (segment, span) => (segment, span.Start, span.End, Fraction.Clamped(span.End - span.Start))).Strict();
        Accessible group = Accessible.Derived with { Role = AccessRole.Group, Label = Label, Orientation = Along };
        View bar = new Plotted(track.Plane, segments.Map((part, index) => {
            TrackSegment segment = part.Segment;
            string written = segment.Value.IfNone(() => ((float)part.Share).ToString("P0", context.Format.Culture));
            View mark = track.Between(part.Start, part.End, track.Band).Map<View>(span => new Mark(span) {
                Style = new(segment.Role.IfNone(StyleRole.Span)) { States = segment.States, Series = new DataSeries((uint)index) { Color = segment.Color } },
            }).IfNone(Empty);
            return new Pinned(track.Plane.Center, mark with {
                Key = segment.Key,
                Behavior = Behavior.None with { Help = (segment.Help || Some(string.Join(' ', segment.Label, written))).Map<View>(static text => new Text(text)) },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Status,
                    Label = segment.Label,
                    Help = segment.Help,
                    Value = new AccessValue.Ranged((float)part.Share, 0d, 1d) { Description = written },
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = Segments.Count },
                },
            });
        })) { Style = StyleRole.Track, Spoken = group }.Stretched(Along);
        return Segments.IsEmpty ? Empty : ShowCaptions && Along == PhysicalAxis.Horizontal
            ? new Flex(PhysicalAxis.Vertical, bar, new Flex(PhysicalAxis.Horizontal, segments.Map(static part =>
                    (View)new Text(part.Segment.Value.Map(value => $"{part.Segment.Label} {value}").IfNone(part.Segment.Label)) {
                        Role = TypeRole.Note,
                        MaxLines = 1,
                        Style = new(StyleRole.Caption) { States = part.Segment.States },
                        BoxSizing = BoxSizing.Content with { Width = new Sizing.Share(part.Share) },
                    })).Stretched(PhysicalAxis.Horizontal)) { Gap = Gap.Row, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill }, Spoken = group }
            : bar;
    }
}
