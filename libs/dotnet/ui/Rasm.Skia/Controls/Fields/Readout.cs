using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Readout<T>(Bound<T> Value) : View.Component where T : notnull {
    private sealed record Figures(Option<Measurement<T>> Measured, QuantityFormat Format, Option<string> Label, Option<ColorRamp> Thresholds) {
        internal Scale Scale { get; } = Measured.Map(static held => held.Scale).IfNone(Scale.Free);
        internal Option<double> Number { get; } = Measured.Bind(static held => held.Values).Bind(static numbers => numbers.Head).Filter(double.IsFinite);
        internal Fraction Share => Number.Map(Scale.Share).IfNone(Fraction.MinValue);
        internal Option<ColorValue> Tint => from ramp in Thresholds from number in Number from color in ramp.At(Scale.Share(number)) select (ColorValue)new ColorValue.Fixed(color);
    }

    public Option<ControlKind> Kind { get; init; }
    public Option<ValueTrack> Track { get; init; }
    public Option<ColorRamp> Thresholds { get; init; }
    public Option<T> Prior { get; init; }
    public Option<StyleState> Rise { get; init; }
    public Option<Seq<double>> Trend { get; init; }
    public Option<StyleRole> Colored { get; init; } = StyleRole.Stat;

    public override View Build(BuildContext context)
        => Value is Bound<string> text && (Accessibility.Secret || TextField.Masked(text.Domain, Kind))
            ? new TextField(text with { Settable = false }) { Kind = ControlKind.Secret }
            : Presented(Value.Formatted(context.Format), Value.Measured(context.Format));

    private View Presented(QuantityFormat format, Option<Measurement<T>> measured) {
        Option<string> label = measured.Bind(static held => held.Text).Filter(static text => text.Length > 0) || Value.Value.Map(value => Value.Domain.Written(format, value));
        Figures shown = new(measured, format, label, Thresholds);
        Option<Seq<double>> series = measured.Bind(static held => held.Values).Filter(static _ => StateShape.Of<T>() is StateShape.Sequence { Element: StateShape.Value });
        View text = label.Map(held => (View)new Text(held) { Role = TypeRole.Value, MaxLines = 1, Style = new(StyleRole.Readout) { States = Value.States } }).IfNone(Bound.Blank);
        View face = (Kind || series.Map(static _ => ControlKind.Spark)).Match(
            Some: kind => kind.SwitchPartially(
                (Readout: this, Figures: shown, Series: series, Text: text),
                @default: static (held, _) => held.Text,
                meter: static held => new Flex(PhysicalAxis.Horizontal, held.Readout.Metered(held.Figures, ValueTrack.Bar, None), held.Text) {
                    Align = UnitPoint.Center,
                    Width = Sizing.Fill,
                },
                gauge: static held => held.Readout.Metered(held.Figures, ValueTrack.Dial, held.Text with { Style = new(StyleRole.Stat) { States = held.Readout.Value.States } }) with {
                    Accessibility = new() { Role = AccessibilityRole.ProgressBar },
                },
                stat: static held => held.Readout.Stat(held.Figures),
                spark: static held => (held.Series || held.Readout.Trend).Bind(values => Spark(values, held.Figures.Tint)).IfNone(held.Text)),
            None: () => text);
        return (face with {
            Accessibility = face.Accessibility with {
                Role = face.Accessibility.Role || Some(AccessibilityRole.Status),
                Value = label,
                Range = shown.Number.Filter(_ => measured.Bind(static held => held.Values).Exists(static numbers => numbers.Count is 1))
                    .Map(number => new AccessibilityRange(number, shown.Scale.Ends.Low, shown.Scale.Ends.High)),
            },
        }).Showing(Value);
    }

    private View Metered(Figures figures, ValueTrack standard, Option<View> center) {
        ValueTrack track = Track.IfNone(standard);
        Option<ColorValue> tint = figures.Tint;
        View drawn = track.Filled(figures.Share, track is ValueTrack.Line && tint.IsNone ? StyleRole.Span : StyleRole.Series, [], tint,
            Thresholds.ToSeq().Bind(static ramp => ramp.Stops.Zip(ramp.Stops.Tail.Map(static stop => stop.At).Add(Fraction.MaxValue))
                .Map(static range => (range.First.At, range.Second, (ColorValue)new ColorValue.Fixed(range.First.Color)))), center);
        return track is ValueTrack.Arc ? drawn.Stretched(PhysicalAxis.Horizontal) : drawn;
    }

    private View Stat(Figures figures) {
        Option<ColorValue> tint = figures.Tint;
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
                             States = double.Sign(change) switch {
                                 > 0 => toHashSet(Rise.ToSeq()),
                                 < 0 when Rise == Some(StyleState.Good) => [StyleState.Refused],
                                 < 0 when Rise == Some(StyleState.Refused) => [StyleState.Good],
                                 _ => [],
                             },
                         },
                     }).ToSeq()) {
                Baseline = Baseline.First,
            },
        ];
        return Trend.Bind(trend => Spark(trend, tint)).Match<View>(
            Some: spark => new Fitted(Card(head.Add(spark)), Card(head)) { Along = PhysicalAxis.Vertical },
            None: () => Card(head));

        Flex Card(Seq<View> content)
            => new(PhysicalAxis.Vertical, content) {
                Style = new(StyleRole.Card) {
                    Rules = (from role in Colored
                             from color in tint
                             select new StyleSheet([(role, role == StyleRole.Card ? ViewStyle.Contrasting(color) : ViewStyle.Empty with { Text = Some(color) })])).IfNone(StyleSheet.Empty),
                },
                BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
                Accessibility = new() { Role = AccessibilityRole.Group },
            };
    }

    private static Option<View> Spark(Seq<double> values, Option<ColorValue> tint)
        => from across in values.Count >= 2 ? AxisRange.Validated(0f, values.Count - 1).ToOption() : None
           let samples = Samples.Of(values)
           from extent in samples.Extent.Range
           let plane = new PlotPlane.Cartesian(across, extent)
           select (View)new Plotted(plane, new Mark(new Figure.Curve(across, samples) { Fill = Some<Samples>(extent.Low) }) {
               Style = new(StyleRole.Series) { Series = new DataSeries(0) { Color = tint } },
           }) {
               BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
           };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Readout {
    internal static Messages Words { get; } = Messages.Of(typeof(View).Assembly);
}
