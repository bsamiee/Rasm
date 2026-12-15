using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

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
        Scale scale = Numbers<T>.Scaled(Value.Domain);
        Option<double> number = Numbered(Value.Value);
        Option<ColorValue> tint = from ramp in Thresholds from held in number from color in ramp.At(scale.Share(held)) select color;
        Option<Seq<double>> series = StateShape.Of<T>() is StateShape.Sequence { Element: StateShape.Value }
            ? from numbers in Numbers<T>.Derived from held in Value.Value select numbers.Read(held)
            : None;
        View text = Value.Value.Map(_ => (View)new View.Text(Value.Text) { Role = TypeRole.Value, Layout = new() { MaxLines = 1 }, Style = new(StyleRole.Readout) { States = Reading.Marks(Value) } })
            .IfNone(Reading.Dash);
        View shown = (Form || series.Map(static _ => ControlForm.Spark)).Match(
            Some: form => form switch {
                var held when held == ControlForm.Meter => new View.Stack(PhysicalAxis.Horizontal, Reading.Track(Fractioned(scale, number), tint, [], PhysicalAxis.Horizontal), text) {
                    Align = UnitPoint.Center,
                    Sizing = BoxSizing.Content with { Width = Sizing.Fill },
                },
                var held when held == ControlForm.Gauge => Gauge(scale, number, tint, text),
                var held when held == ControlForm.Stat => Stat(scale, number, tint, context),
                var held when held == ControlForm.Spark => (series || Trend).Bind(values => Reading.Spark(values, tint)).IfNone(text),
                _ => text,
            },
            None: () => text);
        return shown with {
            Spoken = shown.Spoken with {
                Role = shown.Spoken.Role || Some(AccessRole.Status),
                Label = Value.Name,
                Help = Value.Help,
                Value = number.Map(held => (AccessValue)new AccessValue.Ranged(held, scale.Low, scale.High)) || Some<AccessValue>(new AccessValue.Text(Value.Text)),
            },
        };
    }

    private View Gauge(Scale scale, Option<double> number, Option<ColorValue> tint, View text) {
        float start = Reading.Top + ((float)Sweep / 2f);
        return new View.Plotted(Reading.Turn,
            Reading.Arc(start, Sweep, Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, []).ToSeq()
            .Map(static arc => new Pinned(Reading.Turn.Center, arc))
            + Thresholds.ToSeq().Bind(ramp => ramp.Stops.Zip(ramp.Stops.Tail.Map(static stop => stop.At).Add(Fraction.MaxValue))
                .Choose(band => Reading.Arc(start, Sweep, band.First.At, band.Second, StyleRole.Series, Some(band.First.Color), [StyleState.Disabled])))
                .Map(static arc => new Pinned(Reading.Turn.Center, arc))
            + Reading.Arc(start, Sweep, Fraction.MinValue, Fractioned(scale, number), StyleRole.Series, tint, []).ToSeq().Map(static arc => new Pinned(Reading.Turn.Center, arc))
            + Seq(new Pinned(Vector2.Zero, text with { Style = new(StyleRole.Stat) { States = Reading.Marks(Value) } }))) {
            Sizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Reading.Turn.Aspect },
            Spoken = Accessible.Derived with { Role = AccessRole.ProgressBar },
        };
    }

    private View Stat(Scale scale, Option<double> number, Option<ColorValue> tint, Context context) {
        Seq<View> head = [
            new View.Text(Value.Name) { Role = TypeRole.Label, Layout = new() { MaxLines = 1 }, Style = new(StyleRole.Caption) },
            new View.Stack(PhysicalAxis.Horizontal,
                Seq<View>(new View.Text(Value.Text) { Role = TypeRole.Figure, Layout = new() { MaxLines = 1 }, Style = new(StyleRole.Stat) { States = Reading.Marks(Value) } })
                + (from prior in Numbered(Prior)
                   from held in number
                   let change = held - prior
                   select (View)new View.Text((change > 0d ? context.Format.Culture.NumberFormat.PositiveSign : "") + (prior switch {
                       0d => context.Format.Write(scale.Quantity, change),
                       _ => context.Format.Write(Scale.Percent.Quantity, change / double.Abs(prior)),
                   })) {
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
        return Trend.Bind(trend => Reading.Spark(trend, tint)).Match(
            Some: spark => (View)new View.Fitted(Card(head.Add(spark), tint), Card(head, tint)) { Along = PhysicalAxis.Vertical },
            None: () => Card(head, tint));
    }

    private View Card(Seq<View> content, Option<ColorValue> tint)
        => new View.Stack(PhysicalAxis.Vertical, content) {
            Style = new(StyleRole.Card) { Rules = (from mode in Coloring from color in tint select mode.Sheet(color)).IfNone(StyleSheet.Empty) },
            Sizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };

    private static Option<double> Numbered(Option<T> value) => from numbers in Numbers<T>.Derived from held in value from first in numbers.Read(held).Head select first;

    private static Fraction Fractioned(Scale scale, Option<double> number) => number.Map(scale.Share).IfNone(Fraction.MinValue);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Reading {
    internal const float Top = 0.25f;
    internal static readonly PlotPlane.Polar Turn = new(new Axis.Linear(AxisRange.Unit), Some<Axis>(new Axis.Linear(AxisRange.Unit)));
    private static readonly AxisRange s_annulus = new((float)Fraction.Half, (float)Fraction.MaxValue);

    internal static View Dash { get; } = new View.Layers { Style = new(StyleRole.Checkmark) { States = [StyleState.Mixed] } };

    public static View Of(Progress progress, ControlForm form)
        => progress switch {
            Progress.Running running => running.Share.Match(
                Some: share => Filled(share, form, running.Work, []),
                None: () => Busy(form)),
            Progress.Waiting => Busy(form),
            Progress.Done => Filled(Fraction.MaxValue, form, None, []),
            Progress.Failed { Reason: var reason } => Filled(Fraction.MaxValue, form, None, [StyleState.Refused]) with {
                Behavior = Behavior.None with { Help = Some<View>(new View.Text(reason.Message) { Role = TypeRole.Note }) },
            },
        };

    internal static HashSet<StyleState> Marks(Bound bound)
        => toHashSet(Seq((Holds: bound.Changed, State: StyleState.Changed), (Holds: bound.Mixed, State: StyleState.Mixed), (Holds: bound.Refused.IsSome, State: StyleState.Refused))
            .Filter(static mark => mark.Holds)
            .Map(static mark => mark.State));

    internal static View Track(Fraction share, Option<ColorValue> tint, HashSet<StyleState> states, PhysicalAxis along)
        => new View.Plotted(PlotPlane.Track.Unit(along), AxisRange.Validated((float)Fraction.MinValue, (float)share).ToOption()
            .Map(span => new Pinned(Vector2.Zero, new View.Mark(along.Map(horizontal: new Figure.Region { First = span }, vertical: new Figure.Region { Second = span })) {
                Style = new(StyleRole.Span) { States = states, Series = new DataSeries(0) { Color = tint } },
            })).ToSeq()) {
            Style = new(StyleRole.Track) { States = states },
        }.Stretched(along);

    internal static Option<View> Arc(float start, Fraction sweep, Fraction from, Fraction to, StyleRole role, Option<ColorValue> tint, HashSet<StyleState> states)
        => AxisRange.Validated(start - ((float)sweep * (float)to), start - ((float)sweep * (float)from)).ToOption()
            .Map(span => (View)new View.Mark(new Figure.Region { First = span, Second = s_annulus }) { Style = new(role) { States = states, Series = new DataSeries(0) { Color = tint } } });

    internal static Option<View> Spark(Seq<double> values, Option<ColorValue> tint) {
        Samples samples = new(values.Map(static held => (float)held).ToArray());
        return from across in AxisRange.Validated(0f, values.Count - 1).ToOption()
               from extent in samples.Extent
               let plane = new PlotPlane.Cartesian(new Axis.Linear(across), new Axis.Linear(extent))
               select (View)new View.Plotted(plane, new Pinned(plane.Center, new View.Mark(new Figure.Curve(across, samples) { Fill = new Floor.Baseline(extent.Low) }) {
                   Style = new(StyleRole.Series) { Series = new DataSeries(0) { Color = tint } },
               })) {
                   Sizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
               };
    }

    private static View Filled(Fraction share, ControlForm form, Option<(long Done, long Total)> work, HashSet<StyleState> states) {
        View drawn = form == ControlForm.Gauge
            ? new View.Plotted(Turn, Seq(Arc(Top, Fraction.MaxValue, Fraction.MinValue, Fraction.MaxValue, StyleRole.Track, None, states), Arc(Top, Fraction.MaxValue, Fraction.MinValue, share, StyleRole.Span, None, states))
                .Somes().Map(static arc => new Pinned(Turn.Center, arc))) {
                Style = new(StyleRole.Spinner) { States = states },
                Sizing = BoxSizing.Content with { Aspect = Turn.Aspect },
            }
            : Track(share, None, states, PhysicalAxis.Horizontal);
        return drawn with {
            Spoken = Accessible.Derived with {
                Role = AccessRole.ProgressBar,
                Value = work.Map(static counts => (AccessValue)new AccessValue.Ranged(counts.Done, 0d, counts.Total)) || Some<AccessValue>(new AccessValue.Ranged((float)share, 0d, 1d)),
            },
        };
    }

    private static View Busy(ControlForm form)
        => new View.Layers {
            Style = new(form == ControlForm.Gauge ? StyleRole.Spinner : StyleRole.Track) { States = [StyleState.Busy] },
            Spoken = Accessible.Derived with { Role = AccessRole.ProgressBar },
        };
}

[SmartEnum]
public sealed partial class Polarity {
    public static readonly Polarity Positive = new(1), Negative = new(-1);

    internal int Sign { get; }
}

[SmartEnum]
public sealed partial class ColorMode {
    public static readonly ColorMode Value = new(static color => new StyleSheet(HashMap((StyleRole.Stat, ViewStyle.Empty with { Text = Some(color) }))));
    public static readonly ColorMode Background = new(static color => new StyleSheet(HashMap((StyleRole.Card, ViewStyle.Empty with {
        Fills = Some(Seq<Material>(new Material.Solid(color))),
        Text = Some<ColorValue>(new ColorValue.Contrasting(color, [new ColorValue.Ink(Ink.Strong), new ColorValue.Ground()])),
    }))));

    [UseDelegateFromConstructor]
    internal partial StyleSheet Sheet(ColorValue color);
}
