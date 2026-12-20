using System.Numerics;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;

namespace Rasm.Presentation.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Reading<T>(Bound<T> Value) : View.Component where T : notnull {
    public Option<ControlForm> Form { get; init; }
    public Option<ColorRamp> Thresholds { get; init; }
    public Option<T> Prior { get; init; }
    public Option<Polarity> Polarity { get; init; }
    public Option<Seq<double>> Trend { get; init; }
    public Option<ColorMode> Coloring { get; init; } = ColorMode.Value;
    public Fraction Sweep { get; init; } = new(0.75f);

    // --- [DRAWING]

    public override View Drawn(Context context) {
        QuantityFormat format = Value.Formatted(context.Format);
        Option<Seq<double>> values = Numbers<T>.Derived.Bind(numbers => Value.Value.Map(value => numbers.Read(value).Strict()));
        Scale domain = Numbers<T>.Scaled(Value.Domain);
        Scale scale = domain.Over(values.IfNone([]));
        Option<double> number = values.Bind(static held => held.Head);
        Option<ColorValue> tint = from ramp in Thresholds from held in number from color in ramp.At(scale.Share(held)) select color;
        Option<Seq<double>> series = values.Filter(static _ => StateShape.Of<T>() is StateShape.Sequence { Element: StateShape.Value });
        Option<string> label = Value.Value.Map(value => Value.Domain.Written(format, value));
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
        return shown with {
            Spoken = shown.Spoken with {
                Role = shown.Spoken.Role || Some(AccessRole.Status),
                Label = Value.Name,
                Help = Value.Help,
                Value = number.Map(held => (AccessValue)new AccessValue.Ranged(held, domain.Ends.Low, domain.Ends.High) { Description = label })
                    || label.Map<AccessValue>(static held => new AccessValue.Text(held)),
            },
        };
    }

    private Plotted Gauge(Scale scale, Option<double> number, Option<ColorValue> tint, View text) {
        float start = Reading.Top + (float)Sweep / 2f;
        return new Plotted(Reading.Turn,
            (Reading.Arc(start, Sweep, Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, []).ToSeq()
             + Thresholds.ToSeq().Bind(ramp => ramp.Stops.Zip(ramp.Stops.Tail.Map(static stop => stop.At).Add(Fraction.MaxValue))
                 .Choose(band => Reading.Arc(start, Sweep, band.First.At, band.Second, StyleRole.Series, Some(band.First.Color), [StyleState.Muted])))
             + Reading.Arc(start, Sweep, Fraction.MinValue, Fractioned(scale, number), StyleRole.Series, tint, []).ToSeq())
                .Map(static arc => new Pinned(Reading.Turn.Center, arc))
            + Seq(new Pinned(Vector2.Zero, text with { Style = new(StyleRole.Stat) { States = Value.Marks } }))) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Reading.Turn.Aspect },
            Spoken = Accessible.Derived with { Role = AccessRole.ProgressBar },
        };
    }

    private View Stat(Scale scale, Option<double> number, Option<ColorValue> tint, QuantityFormat format, Option<string> label) {
        Option<(string Figure, Option<string> Unit)> shown = number.Map(held => format.Parts(scale.Notation, held))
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
            Empty or Failed => Message.Map(text => (View)new View.Text(text) { Role = TypeRole.Note }).IfNone(() => new View.Layers()) with {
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
        if (Segments.IsEmpty) return new Layers();
        TrackPartition partition = Boundaries
            .Filter(edges => edges.Count == Segments.Count + 1)
            .Map(TrackPartition.FromEdges)
            .IfNone(() => TrackPartition.FromWidths(Segments.Map(static segment => float.Max(0f, segment.Weight))));
        Seq<(float Start, float End)> spans = partition.Spans;
        int count = Segments.Count;
        View bar = new Plotted(PlotPlane.Track.Unit(Along), Segments.Zip(spans).Map((held, index) => {
            (TrackSegment segment, (float start, float end)) = held;
            Option<AxisRange> range = AxisRange.Validated(start, end).ToOption();
            float share = float.Clamp(end - start, 0f, 1f);
            string spokenValue = segment.Value.IfNone(() => share.ToString("P0", context.Format.Culture));
            return range.Map(span => new Pinned(Vector2.Zero, new Mark(Along.Map(
                horizontal: new Figure.Region { First = span },
                vertical: new Figure.Region { Second = span })) {
                Key = segment.Key,
                Style = new(segment.Role.IfNone(StyleRole.Span)) {
                    States = segment.States,
                    Series = new DataSeries((uint)index) { Color = segment.Color },
                },
                Behavior = Behavior.None with {
                    Help = (segment.Help || Some($"{segment.Label}: {spokenValue}")).Map<View>(static text => new Text(text)),
                },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Status,
                    Label = segment.Label,
                    Help = segment.Help,
                    Value = new AccessValue.Ranged(share, 0d, 1d) { Description = Some(spokenValue) },
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = count },
                },
            }));
        }).Somes()) {
            Style = new(StyleRole.Track),
            Spoken = Accessible.Derived with {
                Role = AccessRole.Group,
                Label = Label,
                Orientation = Along,
            },
        }.Stretched(Along);

        if (!ShowCaptions || Along != PhysicalAxis.Horizontal) return bar;

        View captions = new Flex(PhysicalAxis.Horizontal, Segments.Zip(spans).Map(held => {
            (TrackSegment segment, (float start, float end)) = held;
            float share = float.Clamp(end - start, 0f, 1f);
            string caption = segment.Value.Map(value => $"{segment.Label} {value}").IfNone(segment.Label);
            return (View)new Text(caption) {
                Role = TypeRole.Note,
                MaxLines = 1,
                Style = new(StyleRole.Caption) { States = segment.States },
                BoxSizing = BoxSizing.Content with { Width = new Sizing.Share(Fraction.Clamped(share)) },
            };
        })) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };

        return new Flex(PhysicalAxis.Vertical, bar, captions) {
            Gap = Gap.Row,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = Label },
        };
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

    internal static PlotPlane.Polar Turn { get; } = PlotPlane.Polar.Unit with { Angle = PlotPlane.Cartesian.Unit.X };

    public static View Segments(Seq<TrackSegment> segments, Option<PhysicalAxis> along = default, Option<Seq<float>> boundaries = default, bool showCaptions = true)
        => new SegmentTrack(segments) { Along = along.IfNone(PhysicalAxis.Horizontal), Boundaries = boundaries, ShowCaptions = showCaptions };

    public static View Of(Progress progress, ControlForm form)
        => progress switch {
            Progress.Running running => running.Share.Match(
                Some: share => Filled(share, form, running.Work),
                None: () => Busy(form)),
            Progress.Waiting => Busy(form),
            Progress.Done => Ended(StyleState.Good, None),
            Progress.Failed { Reason: var reason } => Ended(StyleState.Refused, Some<View>(new View.Text(reason.Message) { Role = TypeRole.Note })),
        };

    internal static View Marked(View drawn, Bound bound)
        => drawn with {
            Style = drawn.Style with { States = drawn.Style.States.Union(bound.Marks) },
            Spoken = drawn.Spoken with { Label = bound.Name, Help = bound.Help },
        };

    internal static View Track(Fraction share, Option<ColorValue> tint, HashSet<StyleState> states, PhysicalAxis along)
        => new View.Plotted(PlotPlane.Track.Unit(along), AxisRange.Validated((float)Fraction.MinValue, (float)share).ToOption()
            .Map(span => new Pinned(Vector2.Zero, new View.Mark(along.Map(horizontal: new Figure.Region { First = span }, vertical: new Figure.Region { Second = span })) {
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

    private static View Filled(Fraction share, ControlForm form, Option<(long Done, long Total)> work) {
        View drawn = form == ControlForm.Gauge
            ? new View.Plotted(Turn, Seq(Arc(Top, Fraction.MaxValue, Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, []),
                Arc(Top, Fraction.MaxValue, Fraction.MinValue, share, StyleRole.Span, None, []))
                .Somes().Map(static arc => new Pinned(Turn.Center, arc))) {
                Style = new(StyleRole.Spinner),
                BoxSizing = BoxSizing.Content with { Aspect = Turn.Aspect },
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

    private static View.Layers Ended(StyleState state, Option<View> help)
        => new() {
            Style = new(StyleRole.Status) { States = [state] },
            Behavior = Behavior.None with { Help = help },
            Spoken = Accessible.Derived with { Role = AccessRole.ProgressBar, Value = Some<AccessValue>(new AccessValue.Ranged(1d, 0d, 1d)) },
        };

    private static View.Layers Busy(ControlForm form)
        => new() {
            Style = new(form == ControlForm.Gauge ? StyleRole.Spinner : StyleRole.Track) { States = [StyleState.Busy] },
            Spoken = Accessible.Derived with { Role = AccessRole.ProgressBar },
        };
}
