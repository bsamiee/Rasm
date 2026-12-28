using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Readout<T>(Bound<T> Value) : View.Component where T : notnull {
    private sealed record Figures(Option<Measurement<T>> Measured, QuantityFormat Format, Option<string> Label, Option<ColorValue> Tint) {
        internal Scale Scale { get; } = Measured.Map(static held => held.Scale).IfNone(Scale.Free);
        internal Option<double> Number { get; } = Measured.Bind(static held => held.Values).Bind(static numbers => numbers.Head).Filter(double.IsFinite);
        internal Fraction Share => Number.Map(Scale.Share).IfNone(Fraction.MinValue);
    }

    public Option<ControlKind> Kind { get; init; }
    public Option<ValueTrack> Track { get; init; }
    public Option<ColorRamp> Thresholds { get; init; }
    public Option<T> Prior { get; init; }
    public Option<Polarity> Polarity { get; init; }
    public Option<Seq<double>> Trend { get; init; }
    public Option<ColorMode> Coloring { get; init; } = ColorMode.Value;

    public override View Drawn(Context context) {
        QuantityFormat format = Value.Formatted(context.Format);
        Option<Measurement<T>> measured = Value.Measured(context.Format);
        Option<string> label = measured.Bind(static held => held.Text).Filter(static text => text.Length > 0) || Value.Value.Map(value => Value.Domain.Written(format, value));
        Figures figures = new(measured, format, label, None);
        Figures shown = figures with {
            Tint = from ramp in Thresholds from number in figures.Number from color in ramp.At(figures.Scale.Share(number)) select (ColorValue)new ColorValue.Fixed(color),
        };
        Option<Seq<double>> series = measured.Bind(static held => held.Values).Filter(static _ => StateShape.Of<T>() is StateShape.Sequence { Element: StateShape.Value });
        View text = label.Map(held => (View)new Text(held) { Role = TypeRole.Value, MaxLines = 1, Style = new(StyleRole.Readout) { States = Value.States } }).IfNone(Bound.Blank);
        View face = (Kind || series.Map(static _ => ControlKind.Spark)).Match(
            Some: kind => kind.SwitchPartially(
                (Readout: this, Figures: shown, Series: series, Text: text),
                @default: static (held, _) => held.Text,
                meter: static held => new Flex(PhysicalAxis.Horizontal, held.Readout.Metered(held.Figures, ValueTrack.Bar, None), held.Text) {
                    Align = UnitPoint.Center,
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                },
                gauge: static held => held.Readout.Metered(held.Figures, ValueTrack.Dial, held.Text with { Style = new(StyleRole.Stat) { States = held.Readout.Value.States } }) with {
                    Spoken = Accessible.Derived with { Role = AccessRole.ProgressBar },
                },
                stat: static held => held.Readout.Stat(held.Figures),
                spark: static held => (held.Series || held.Readout.Trend).Bind(values => Spark(values, held.Figures.Tint)).IfNone(held.Text)),
            None: () => text);
        return (face with {
            Spoken = face.Spoken with {
                Role = face.Spoken.Role || Some(AccessRole.Status),
                Value = shown.Number.Filter(_ => measured.Bind(static held => held.Values).Exists(static numbers => numbers.Count is 1))
                    .Map(number => (AccessValue)new AccessValue.Ranged(number, shown.Scale.Ends.Low, shown.Scale.Ends.High) { Description = label })
                    || label.Map<AccessValue>(static held => new AccessValue.Text(held)),
            },
        }).Showing(Value);
    }

    private View Metered(Figures figures, ValueTrack standard, Option<View> center) {
        ValueTrack track = Track.IfNone(standard);
        View drawn = track.Filled(figures.Share, track is ValueTrack.Line && figures.Tint.IsNone ? StyleRole.Span : StyleRole.Series, [], figures.Tint,
            Thresholds.ToSeq().Bind(static ramp => ramp.Stops.Zip(ramp.Stops.Tail.Map(static stop => stop.At).Add(Fraction.MaxValue))
                .Map(static range => (range.First.At, range.Second, (ColorValue)new ColorValue.Fixed(range.First.Color)))), center);
        return track is ValueTrack.Arc ? drawn.Stretched(PhysicalAxis.Horizontal) : drawn;
    }

    private View Stat(Figures figures) {
        Option<(string Figure, Option<string> Unit)> shown = figures.Number.Map(number => figures.Format.Parts(figures.Scale.Notation, number))
            .Filter(parts => parts.Unit.IsSome || figures.Label.ForAll(text => string.Equals(text, parts.Figure, StringComparison.Ordinal)))
            || figures.Label.Map(static text => (Figure: text, Unit: Option<string>.None));
        Seq<View> head = [
            new Text(Value.Name) { Role = TypeRole.Label, MaxLines = 1, Style = StyleRole.Caption },
            new Flex(PhysicalAxis.Horizontal,
                Seq(shown.Map(held => (View)new Text(held.Figure) { Role = TypeRole.Figure, MaxLines = 1, Style = new(StyleRole.Stat) { States = Value.States } }).IfNone(Bound.Blank))
                + shown.Bind(static held => held.Unit).Map(static unit => (View)new Text(unit) { Role = TypeRole.Label, MaxLines = 1, Style = StyleRole.Caption }).ToSeq()
                + (from measured in figures.Measured
                     from prior in Prior.Bind(value => measured.Numbers.Read(value).Head)
                     from number in figures.Number
                     let change = number - prior
                     where double.IsFinite(change)
                     let magnitude = prior is 0d ? figures.Format.Write(figures.Scale.Notation, change) : figures.Format.Write(Scale.Percent.Notation, change / double.Abs(prior))
                     let written = change > 0d && !(prior is 0d && figures.Scale.Notation is Notation.Number { Signed: true })
                         ? figures.Format.Culture.NumberFormat.PositiveSign + magnitude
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
        return Trend.Bind(trend => Spark(trend, figures.Tint)).Match<View>(
            Some: spark => new Fitted(Card(head.Add(spark)), Card(head)) { Along = PhysicalAxis.Vertical },
            None: () => Card(head));

        Flex Card(Seq<View> content)
            => new(PhysicalAxis.Vertical, content) {
                Style = new(StyleRole.Card) { Rules = (from mode in Coloring from color in figures.Tint select mode.Sheet(color)).IfNone(StyleSheet.Empty) },
                BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
                Spoken = Accessible.Derived with { Role = AccessRole.Group },
            };
    }

    private static Option<View> Spark(Seq<double> values, Option<ColorValue> tint)
        => from across in values.Count >= 2 ? AxisRange.Validated(0f, values.Count - 1).ToOption() : None
           let samples = new Samples(values.Map(static held => (float)held).ToArray())
           from extent in samples.Extent
           let plane = new PlotPlane.Cartesian(new Axis.Linear(across), new Axis.Linear(extent))
           select (View)new Plotted(plane, new Pinned(plane.Center, new Mark(new Figure.Curve(across, samples) { Fill = new Floor.Baseline(extent.Low) }) {
               Style = new(StyleRole.Series) { Series = new DataSeries(0) { Color = tint } },
           })) {
               BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
           };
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
    public static readonly ColorMode Background = new(static color => new StyleSheet([(StyleRole.Card, ViewStyle.Contrasting(color))]));

    [UseDelegateFromConstructor]
    internal partial StyleSheet Sheet(ColorValue color);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Readout {
    internal static Messages Words { get; } = Messages.Of(typeof(View).Assembly);

    internal static View Dismissed(Bound bound, QuantityFormat format, IO<Unit> clear)
        => Buttons.Dismiss(new Key.Named("Clear").Under(bound.Key), Words.Write(format.Culture, "Value.Clear", ("field", bound.Name)), clear);
}
