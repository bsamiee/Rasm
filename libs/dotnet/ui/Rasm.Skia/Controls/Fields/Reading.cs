using System.Numerics;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Reading<T>(Bound<T> Value) : View.Component where T : notnull {
    public Option<ControlForm> Form { get; init; }
    public Option<ColorRamp> Thresholds { get; init; }
    public Option<T> Prior { get; init; }
    public Option<Polarity> Polarity { get; init; }
    public Option<Seq<double>> Trend { get; init; }
    public Option<ColorMode> Coloring { get; init; } = ColorMode.Value;
    public Fraction Sweep { get; init; } = new(0.75f);

    public override View Drawn(Context context) {
        QuantityFormat format = Value.Formatted(context.Format);
        Option<Seq<double>> values = Numbers<T>.Derived.Bind(numbers => Value.Value.Map(value => numbers.Read(value).Strict()));
        Scale domain = Numbers<T>.Scaled(Value.Domain);
        Scale scale = domain.Over(values.IfNone([]));
        Option<double> number = values.Bind(static held => held.Head).Filter(double.IsFinite);
        Option<ColorValue> tint = from ramp in Thresholds from held in number from color in ramp.At(scale.Share(held)) select color;
        Option<Seq<double>> series = values.Filter(static _ => StateShape.Of<T>() is StateShape.Sequence { Element: StateShape.Value });
        Option<string> label = Value.Value.Map(value => values.Map(shown => Domain<T>.Displayed(value, scale.Notation, format, shown))
            .Filter(static text => text.Length > 0).IfNone(() => Value.Domain.Written(format, value)));
        View text = label.Map(held => (View)new Text(held) { Role = TypeRole.Value, MaxLines = 1, Style = new(StyleRole.Readout) { States = Value.Marks } })
            .IfNone(Bound.Blank);
        View shown = (Form || series.Map(static _ => ControlForm.Spark)).Match(
            Some: form => form.SwitchPartially(
                (Reading: this, Scale: scale, Number: number, Tint: tint, Text: text, Series: series, Format: format, Label: label),
                @default: static (held, _) => held.Text,
                meter: static held => new Flex(PhysicalAxis.Horizontal, Reading.Track(Fractioned(held.Scale, held.Number), held.Tint, [], PhysicalAxis.Horizontal), held.Text) {
                    Align = UnitPoint.Center,
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                },
                gauge: static held => held.Reading.Gauge(held.Scale, held.Number, held.Tint, held.Text),
                stat: static held => held.Reading.Stat(held.Scale, held.Number, held.Tint, held.Format, held.Label),
                spark: static held => (held.Series || held.Reading.Trend).Bind(values => Reading.Spark(values, held.Tint)).IfNone(held.Text)),
            None: () => text);
        return Reading.Marked(shown with {
            Spoken = shown.Spoken with {
                Role = shown.Spoken.Role || Some(AccessRole.Status),
                Value = number.Filter(_ => values.Exists(static held => held.Count is 1))
                    .Map(held => (AccessValue)new AccessValue.Ranged(held, scale.Ends.Low, scale.Ends.High) { Description = label })
                    || label.Map<AccessValue>(static held => new AccessValue.Text(held)),
            },
        }, Value);
    }

    private Plotted Gauge(Scale scale, Option<double> number, Option<ColorValue> tint, View text) {
        float start = Reading.Top + (float)Sweep / 2f;
        return new Plotted(PlotPlane.Polar.Unit,
            (Reading.Arc(start, Sweep, Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, []).ToSeq()
             + Thresholds.ToSeq().Bind(ramp => ramp.Stops.Zip(ramp.Stops.Tail.Map(static stop => stop.At).Add(Fraction.MaxValue))
                 .Choose(band => Reading.Arc(start, Sweep, band.First.At, band.Second, StyleRole.Series, Some(band.First.Color), [StyleState.Muted])))
             + Reading.Arc(start, Sweep, Fraction.MinValue, Fractioned(scale, number), StyleRole.Series, tint, []).ToSeq())
                .Map(static arc => new Pinned(PlotPlane.Polar.Unit.Center, arc))
            + Seq(new Pinned(Vector2.Zero, text with { Style = new(StyleRole.Stat) { States = Value.Marks } }))) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = PlotPlane.Polar.Unit.Aspect },
            Spoken = Accessible.Derived with { Role = AccessRole.ProgressBar },
        };
    }

    private View Stat(Scale scale, Option<double> number, Option<ColorValue> tint, QuantityFormat format, Option<string> label) {
        Option<(string Figure, Option<string> Unit)> shown = number.Map(held => format.Parts(scale.Notation, held))
            .Filter(parts => parts.Unit.IsSome || label.ForAll(text => string.Equals(text, parts.Figure, StringComparison.Ordinal)))
            || label.Map(static held => (Figure: held, Unit: Option<string>.None));
        Seq<View> head = [
            new Text(Value.Name) { Role = TypeRole.Label, MaxLines = 1, Style = new(StyleRole.Caption) },
            new Flex(PhysicalAxis.Horizontal,
                Seq(shown.Map(held => (View)new Text(held.Figure) { Role = TypeRole.Figure,
                    MaxLines = 1, Style = new(StyleRole.Stat) { States = Value.Marks } }).IfNone(Bound.Blank))
                + shown.Bind(static held => held.Unit).Map(static unit => (View)new Text(unit) { Role = TypeRole.Label, MaxLines = 1, Style = new(StyleRole.Caption) }).ToSeq()
                + (from prior in Numbers<T>.Derived.Bind(numbers => Prior.Bind(value => numbers.Read(value).Head))
                   from held in number
                   let change = held - prior
                   where double.IsFinite(change)
                   let magnitude = prior is 0d ? format.Write(scale.Notation, change) : format.Write(Scale.Percent.Notation, change / double.Abs(prior))
                   let written = change > 0d && !(prior is 0d && scale.Notation is Notation.Number { Signed: true })
                       ? format.Culture.NumberFormat.PositiveSign + magnitude
                       : magnitude
                   select (View)new Text(written) {
                       Role = TypeRole.Note,
                       Style = new(StyleRole.Label) {
                           States = Polarity.Map(polarity => double.Sign(change) * polarity.Sign).IfNone(0) switch {
                               > 0 => [StyleState.Good],
                               < 0 => [StyleState.Refused],
                               _ => [],
                           },
                       },
                   }).ToSeq()) {
                Baseline = Baseline.First,
            },
        ];
        return Trend.Bind(trend => Reading.Spark(trend, tint)).Match<View>(
            Some: spark => new Fitted(Card(head.Add(spark), tint), Card(head, tint)) { Along = PhysicalAxis.Vertical },
            None: () => Card(head, tint));
    }

    private Flex Card(Seq<View> content, Option<ColorValue> tint)
        => new(PhysicalAxis.Vertical, content) {
            Style = new(StyleRole.Card) { Rules = (from mode in Coloring from color in tint select mode.Sheet(color)).IfNone(StyleSheet.Empty) },
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };

    private static Fraction Fractioned(Scale scale, Option<double> number) => number.Map(scale.Share).IfNone(Fraction.MinValue);
}

public closed record Content<T> where T : notnull {
    public sealed record Pending : Content<T> {
        public Option<T> Prior { get; init; }
        public Option<Progress> Work { get; init; }
    }

    public sealed record Ready(T Value) : Content<T>;

    public sealed record Empty(string Reason) : Content<T>;

    public sealed record Failed(Error Error) : Content<T>;

    public Option<T> Current
        => this switch {
            Pending pending => pending.Prior,
            Ready ready => ready.Value,
            Empty or Failed => None,
        };

    public HashSet<StyleState> States
        => this switch {
            Pending => [StyleState.Busy],
            Ready or Empty => [],
            Failed => [StyleState.Refused],
        };

    public Option<string> Message
        => this switch {
            Pending or Ready => None,
            Empty empty => empty.Reason,
            Failed { Error: { IsExpected: true } error } => error.Message,
            Failed => None,
        };

    public Content<T> Requested(Option<Progress> work) => new Pending { Prior = Current, Work = work };

    public View Drawn(Func<T, View> ready)
        => this switch {
            Pending pending => pending.Prior.Map(value => ready(value).WithState(StyleState.Busy)).IfNone(() => new ProgressIndicator(pending.Work.IfNone(new Progress.Waiting()))),
            Ready held => ready(held.Value),
            Empty or Failed => Message.Map(static text => (View)new View.Text(text) { Role = TypeRole.Note }).IfNone(static () => new View.Layers()) with {
                Style = Look.None with { States = States },
                Spoken = Accessible.Derived with { Role = AccessRole.Status },
            },
        };
}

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
        TrackPartition partition = Boundaries.Filter(edges => edges.Count == Segments.Count + 1).Map(TrackPartition.FromEdges)
            .IfNone(() => TrackPartition.FromWidths(Segments.Map(static segment => segment.Weight)));
        Seq<(TrackSegment Segment, float Start, float End, Fraction Share)> segments = Segments.Zip(partition.Spans,
            static (segment, span) => (segment, span.Start, span.End, Fraction.Clamped(span.End - span.Start))).Strict();
        Accessible group = Accessible.Derived with { Role = AccessRole.Group, Label = Label, Orientation = Along };
        View bar = new Plotted(PlotPlane.Track.Unit(Along), segments.Map((part, index) => {
            TrackSegment segment = part.Segment;
            string written = segment.Value.IfNone(() => ((float)part.Share).ToString("P0", context.Format.Culture));
            View mark = AxisRange.Validated(part.Start, part.End).ToOption().Map<View>(span => new Mark(Reading.Band(Along, span)) {
                Style = new(segment.Role.IfNone(StyleRole.Span)) { States = segment.States, Series = new DataSeries((uint)index) { Color = segment.Color } },
            }).IfNone(Empty);
            return new Pinned(Vector2.Zero, mark with {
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
        })) { Style = new(StyleRole.Track), Spoken = group }.Stretched(Along);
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

public sealed record ProgressIndicator(Progress Progress) : View.Component {
    public ControlForm Form { get; init; } = ControlForm.Meter;

    public override View Drawn(Context context) => Reading.Of(Progress, Form);
}

[SmartEnum]
public sealed partial class Polarity {
    public static readonly Polarity Positive = new(1);
    public static readonly Polarity Negative = new(-1);

    internal int Sign { get; }
}

[SmartEnum]
public sealed partial class ColorMode {
    public static readonly ColorMode Value = new(static color => new StyleSheet([(StyleRole.Stat, ViewStyle.Empty with { Text = Some(color) })]));
    public static readonly ColorMode Background = new(static color => new StyleSheet([(StyleRole.Card, ViewStyle.Empty with {
        Fills = Some(Seq<Material>(new Material.Solid(color))),
        Text = Some<ColorValue>(new ColorValue.Contrasting(color, [new ColorValue.Ink(Ink.Strong), new ColorValue.Ground()])),
    })]));

    [UseDelegateFromConstructor]
    internal partial StyleSheet Sheet(ColorValue color);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Content {
    public static Content<T> Arrived<T>(Fin<T> arrival) where T : notnull
        => arrival.Match<Content<T>>(Succ: static value => new Content<T>.Ready(value), Fail: static error => new Content<T>.Failed(error));
}

public static class Reading {
    internal const float Top = 0.25f;
    private static readonly AxisRange s_annulus = new((float)Fraction.Half, (float)Fraction.MaxValue);

    // --- [PROGRESS]

    public static View Of(Progress progress, ControlForm form)
        => progress switch {
            Progress.Running running => running.Share.Match(
                Some: share => Filled(share, form, running.Work),
                None: () => Busy(form)),
            Progress.Waiting => Busy(form),
            Progress.Done => new View.Layers {
                Style = new(StyleRole.Status) { States = [StyleState.Good] },
                Spoken = Accessible.Derived with { Role = AccessRole.ProgressBar, Value = new AccessValue.Ranged(1d, 0d, 1d) },
            },
            Progress.Failed { Reason: var reason } => new View.Layers {
                Style = new(StyleRole.Status) { States = [StyleState.Refused] },
                Behavior = Behavior.None with { Help = new View.Text(reason.Message) { Role = TypeRole.Note } },
                Spoken = Accessible.Derived with { Role = AccessRole.Status, StatusText = reason.Message },
            },
        };

    private static View Filled(Fraction share, ControlForm form, Option<(long Done, long Total)> work) {
        View drawn = form == ControlForm.Gauge
            ? new View.Plotted(PlotPlane.Polar.Unit, Seq(Arc(Top, Fraction.MaxValue, Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, []),
                Arc(Top, Fraction.MaxValue, Fraction.MinValue, share, StyleRole.Span, None, []))
                .Somes().Map(static arc => new Pinned(PlotPlane.Polar.Unit.Center, arc))) {
                Style = new(StyleRole.Spinner),
                BoxSizing = BoxSizing.Content with { Aspect = PlotPlane.Polar.Unit.Aspect },
            }
            : Track(share, None, [], PhysicalAxis.Horizontal);
        return drawn with {
            Spoken = Accessible.Derived with {
                Role = AccessRole.ProgressBar,
                Value = work.Map(static counts => (AccessValue)new AccessValue.Ranged(counts.Done, 0d, counts.Total))
                    || Some<AccessValue>(new AccessValue.Ranged((float)share, 0d, 1d)),
            },
        };
    }

    private static View.Layers Busy(ControlForm form)
        => new() {
            Style = new(form == ControlForm.Gauge ? StyleRole.Spinner : StyleRole.Track) { States = [StyleState.Busy] },
            Spoken = Accessible.Derived with { Role = AccessRole.ProgressBar },
        };

    // --- [BINDINGS]

    internal static View Marked(View drawn, Bound bound)
        => drawn with {
            Key = drawn.Key || Some(bound.Key),
            Style = drawn.Style with { States = drawn.Style.States.Union(bound.Marks) },
            Behavior = drawn.Behavior with { Help = bound.Refused.Map<View>(static error => new View.Text(error.Message)) || drawn.Behavior.Help },
            Spoken = Described(bound, drawn.Spoken),
        };

    internal static Accessible Described(Bound bound, Accessible spoken)
        => (Accessible.Derived with {
            Help = bound.Refused.Map(static error => error.Message),
            Validation = bound.Refused.Map(static error => new AccessValidation(Invalid: true) { Message = error.Message }),
        }).Combine(spoken).Combine(Accessible.Derived with { Label = bound.Name, Help = bound.Help });

    internal static string Component(Bound bound, QuantityFormat format, int index, int count)
        => count <= 1 ? bound.Name
            : Messages.Of(typeof(View).Assembly).Write(format.Culture, "Value.Component", ("field", bound.Name), ("index", index + 1));

    internal static View Dismissed(Bound bound, QuantityFormat format, IO<Unit> clear)
        => Forms.Form.Dismiss(clear) with {
            Key = new Key.Named("Clear").Under(bound.Key),
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Messages.Of(typeof(View).Assembly).Write(format.Culture, "Value.Clear", ("field", bound.Name)),
            },
        };

    // --- [MARKS]

    public static View Segments(Seq<TrackSegment> segments, Option<PhysicalAxis> along = default, Option<Seq<float>> boundaries = default, bool showCaptions = true)
        => new SegmentTrack(segments) { Along = along.IfNone(PhysicalAxis.Horizontal), Boundaries = boundaries, ShowCaptions = showCaptions };

    internal static Figure.Region Band(PhysicalAxis along, AxisRange span, Option<AxisRange> cross = default)
        => along.Map(horizontal: new Figure.Region { First = span, Second = cross }, vertical: new Figure.Region { First = cross, Second = span });

    internal static View Track(Fraction share, Option<ColorValue> tint, HashSet<StyleState> states, PhysicalAxis along)
        => new View.Plotted(PlotPlane.Track.Unit(along), AxisRange.Validated((float)Fraction.MinValue, (float)share).ToOption()
            .Map(span => new Pinned(Vector2.Zero, new View.Mark(Band(along, span)) {
                Style = new(StyleRole.Span) { States = states, Series = new DataSeries(0) { Color = tint } },
            })).ToSeq()) {
            Style = new(StyleRole.Track) { States = states },
        }.Stretched(along);

    internal static Option<View> Arc(float start, Fraction sweep, Fraction low, Fraction high, StyleRole role, Option<ColorValue> tint, HashSet<StyleState> states)
        => AxisRange.Validated(start - (float)sweep * (float)high, start - (float)sweep * (float)low).ToOption()
            .Map(span => (View)new View.Mark(new Figure.Region { First = span, Second = s_annulus }) {
                Style = new(role) { States = states, Series = new DataSeries(0) { Color = tint } },
            });

    internal static Option<View> Spark(Seq<double> values, Option<ColorValue> tint)
        => from across in values.Count >= 2 ? AxisRange.Validated(0f, values.Count - 1).ToOption() : None
           let samples = new Samples(values.Map(static held => (float)held).ToArray())
           from extent in samples.Extent
           let plane = new PlotPlane.Cartesian(new Axis.Linear(across), new Axis.Linear(extent))
           select (View)new View.Plotted(plane, new Pinned(plane.Center, new View.Mark(new Figure.Curve(across, samples) { Fill = new Floor.Baseline(extent.Low) }) {
               Style = new(StyleRole.Series) { Series = new DataSeries(0) { Color = tint } },
           })) {
               BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
           };
}
