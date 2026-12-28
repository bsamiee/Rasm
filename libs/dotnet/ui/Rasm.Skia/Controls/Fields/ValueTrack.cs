using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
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

    public override View Build(BuildContext context) {
        ValueTrack track = new ValueTrack.Line(Along);
        TrackPartition partition = Boundaries.Filter(edges => edges.Count == Segments.Count + 1).Map(TrackPartition.FromEdges)
            .IfNone(() => TrackPartition.FromWidths(Segments.Map(static segment => segment.Weight)));
        Seq<(TrackSegment Segment, float Start, float End, Fraction Share)> segments = Segments.Zip(partition.Spans,
            static (segment, span) => (segment, span.Start, span.End, Fraction.Clamped(span.End - span.Start))).Strict();
        Accessible group = Accessible.Derived with { Role = AccessRole.Group, Label = Label, Orientation = Along };
        View bar = new Plotted(track.Plane, segments.Map<Positioned>((part, index) => {
            TrackSegment segment = part.Segment;
            string written = segment.Value.IfNone(() => context.Format.Write(Scale.Percent.Notation, (float)part.Share));
            View mark = track.Between(part.Start, part.End, track.Band).Map<View>(span => new Mark(span) {
                Style = new(segment.Role.IfNone(StyleRole.Span)) { States = segment.States, Series = new DataSeries((uint)index) { Color = segment.Color } },
            }).IfNone(Empty);
            return mark with {
                Key = segment.Key,
                Behavior = Behavior.None with { Help = (segment.Help || Some(string.Join(' ', segment.Label, written))).Map<View>(static text => new Text(text)) },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Status,
                    Label = segment.Label,
                    Help = segment.Help,
                    Value = new AccessValue.Ranged((float)part.Share, 0d, 1d) { Description = written },
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = Segments.Count },
                },
            };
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

public closed record ValueTrack {
    public sealed record Line(PhysicalAxis Along) : ValueTrack;

    public sealed record Arc(Fraction Sweep) : ValueTrack {
        internal double Start => 0.25d + (float)Sweep / 2d;
    }

    private static readonly AxisRange s_rim = new((float)Fraction.Half, (float)Fraction.MaxValue);

    public static ValueTrack Bar { get; } = new Line(PhysicalAxis.Horizontal);
    public static ValueTrack Dial { get; } = new Arc(Fraction.Create(0.75f));
    public static ValueTrack Ring { get; } = new Arc(Fraction.MaxValue);

    public PlotPlane Plane => this switch { Line { Along: var along } => PlotPlane.Track.Unit(along), Arc => PlotPlane.Polar.Unit };

    public AxisRange Band => this switch { Line => AxisRange.Unit, Arc => s_rim };

    public PhysicalAxis Along => this switch { Line { Along: var along } => along, Arc => PhysicalAxis.Horizontal };

    // --- [PLACES]

    public Vector2 At(double share, float across)
        => this switch {
            Line { Along: var along } => along.With(new Vector2(across), (float)share),
            Arc { Start: var start, Sweep: var sweep } => new Vector2((float)Turned(start - (float)sweep * share), across),
        };

    public double Share(Vector2 at)
        => this switch {
            Line { Along: var along } => along.Of(at),
            Arc { Sweep: var sweep } when sweep == Fraction.MinValue => double.NaN,
            Arc { Start: var start, Sweep: var sweep } => Turned(start - at.X) switch {
                var turn when turn <= (float)sweep => turn / (float)sweep,
                var turn => turn < ((float)sweep + 1d) / 2d ? 1d : 0d,
            },
        };

    private static double Turned(double turn) => turn - double.Floor(turn);

    // --- [FIGURES]

    public Figure.Path Across(double share, AxisRange band) => new([At(share, band.From), At(share, band.To)]);

    public Option<Figure.Region> Between(double from, double to, AxisRange band) {
        (double low, double high) = (double.Min(from, to), double.Max(from, to));
        return this switch {
            Line { Along: var along } => Spanned(low, high).Map(span => Figure.Region.Across(along, span, band)),
            Arc { Start: var start, Sweep: var sweep } => Spanned(start - (float)sweep * high, start - (float)sweep * low)
                .Map(span => new Figure.Region { First = span, Second = band }),
        };

        static Option<AxisRange> Spanned(double from, double to) => AxisRange.Validated((float)from, (float)to).ToOption();
    }

    internal View Filled(Fraction share, StyleRole role, HashSet<StyleState> states = default, Option<ColorValue> tint = default,
        Seq<(Fraction From, Fraction To, ColorValue Color)> ranges = default, Option<View> center = default) {
        Seq<View> marks = (this is Arc ? Mark(Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, []) : None).ToSeq()
            + ranges.Choose(range => Mark(range.From, range.To, StyleRole.Series, range.Color, [StyleState.Muted]))
            + Mark(Fraction.MinValue, share, role, tint, states).ToSeq()
            + center.ToSeq();
        View.Plotted drawn = new(Plane, marks.Map<Positioned>(static mark => mark));
        return this switch {
            Line { Along: var along } => (drawn with { Style = new(StyleRole.Track) { States = states } }).Stretched(along),
            Arc => drawn with { BoxSizing = BoxSizing.Content with { Aspect = Plane.Aspect } },
        };

        Option<View> Mark(Fraction from, Fraction to, StyleRole filled, Option<ColorValue> color, HashSet<StyleState> marked)
            => Between((float)from, (float)to, Band).Map(View (region) => new View.Mark(region) {
                Style = new(filled) { States = marked, Series = new DataSeries(0) { Color = color } },
            });
    }
}
