using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorAxis(Axis Axis, ColorRamp Ramp) {
    public Option<Bound<AxisRange>> Filter { get; init; }

    public Option<AxisRange> Window => Filter.Bind(static filter => filter.Value);

    public StyleSheet Rules => new(HashMap((StyleRole.Series, ViewStyle.Empty with { Scale = Ramp })));

    public bool Shows(double value) => Window.ForAll(range => Axis.Contains(range, (float)value));

    public DataSeries Placed(DataSeries series) => series with { Value = series.Value.Map(value => (double)Axis.Fraction((float)value)) };
}

public sealed record LegendEntry(Key Key, string Label) {
    public Figure Figure { get; init; } = new Figure.Region();
    public Option<StyleRole> Role { get; init; }
    public Option<ColorValue> Color { get; init; }
    public Option<double> Value { get; init; }
}

[Description("What the colors of a plot stand for: a swatch for each entry, which shows and hides it where the selection can be set, and the ramp its values are colored by")]
public sealed record Legend(params Seq<LegendEntry> Entries) : View.Component {
    private static readonly Figure s_line = new Figure.Path([new Vector2(0f, 0.5f), new Vector2(1f, 0.5f)]);
    private static readonly Figure s_area = new Figure.Region();

    private static readonly Grips<AxisRange> s_filter = Grips.Fixed(AxisRange.Ends.Map(static end =>
        Lens<AxisRange, Vector2>.New(range => new Vector2(end.Get(range), 0.5f), to => range => end.Set(to.X, range))).Strict());

    private static readonly Mark s_strip =
        new(new Figure.Field(Marks.Steps, 1, new Samples(Generate.LinearSpacedMap(Marks.Steps, 0.5d / Marks.Steps, 1d - 0.5d / Marks.Steps, static at => (float)at)))) {
            Style = StyleRole.Well,
        };

    public Option<Bound<Selection>> Shown { get; init; }
    public Option<ColorAxis> Color { get; init; }

    public Selection Visible => Shown.Bind(static shown => shown.Value).IfNone(() => new Selection.Many(Entries.Map(static entry => entry.Key).Distinct().Strict()));

    public override View Build(BuildContext context)
        => (Color.Map(Ramp).ToSeq() + Some(Visible).Filter(_ => !Entries.IsEmpty).Map(Swatches).ToSeq()) switch {
            [var only] => only,
            var parts => new Flex(PhysicalAxis.Vertical, parts),
        };

    private View Swatches(Selection visible)
        => new Flex(PhysicalAxis.Vertical, Entries.Map((entry, ordinal) => (View)new Flex(PhysicalAxis.Horizontal,
            new Plotted(PlotPlane.Cartesian.Unit, new Mark(entry.Figure switch {
                Figure.Points points => new Figure.Points([new Vector2(0.5f)]) { Marker = points.Marker },
                Figure.Curve { Fill.IsSome: true } or Figure.Path { Closed: true } or Figure.Region or Figure.Bars or Figure.Box or Figure.Field => s_area,
                Figure.Path or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Label => s_line,
            }) {
                Style = new(entry.Role | Some(StyleRole.Series)) { Series = new DataSeries((uint)ordinal) { Color = entry.Color, Value = entry.Value } },
            }) {
                Style = new(StyleRole.Legend) { States = visible.Holds(entry.Key) ? [] : [StyleState.Muted] },
            },
            new Text(entry.Label) { Role = TypeRole.Label }) {
            Key = entry.Key,
            Baseline = Baseline.Cap,
            Accessibility = new() { Label = entry.Label },
        })) {
            Style = StyleRole.Panel,
            Behavior = Behavior.None with {
                Interaction = Shown.Filter(static shown => shown.Settable).Map(shown =>
                    (Interaction)new Interaction.Choose(Entries.Map(static entry => entry.Key).Strict(), shown with { Value = visible }) { Toggles = true }),
            },
        };

    private static View Ramp(ColorAxis color) {
        PlotPlane.Track plane = new(PhysicalAxis.Horizontal, color.Axis);
        return new Plotted(plane, color.Filter.Match<View>(
            Some: filter => new Interaction.Drag<AxisRange>(filter, s_filter).Drawn(plane, s_strip),
            None: static () => s_strip)) {
            Guides = [new Guide(plane.Along)],
            Style = new(StyleRole.Legend) {
                Rules = new(HashMap((StyleRole.Well, ViewStyle.Unpainted with { Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Data())), Scale = color.Ramp }))),
            },
        }.Stretched(plane.Along);
    }
}
