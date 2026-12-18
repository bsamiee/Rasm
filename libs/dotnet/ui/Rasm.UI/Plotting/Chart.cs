using System.Numerics;
using System.Numerics.Tensors;
using MathNet.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorAxis(Axis Axis, ColorRamp Ramp) {
    public Option<Bound<AxisRange>> Filter { get; init; }

    internal static DataSeries Series(Option<ColorAxis> color, uint ordinal, Option<ColorValue> fixedColor, Option<double> value)
        => new(ordinal) { Color = fixedColor, Value = value.Map(held => color.Map(axis => (double)axis.Axis.Fraction((float)held)).IfNone(held)) };

    internal static bool Shows(Option<ColorAxis> color, Option<double> value)
        => color.ForAll(axis => value.ForAll(held => axis.Filter.Bind(static filter => filter.Value).ForAll(range => axis.Axis.Contains(range, (float)held))));

    internal static StyleSheet Sheet(Option<ColorAxis> color)
        => color.Map(static axis => new StyleSheet(HashMap((StyleRole.Series, ViewStyle.Empty with { Scale = axis.Ramp })))).IfNone(StyleSheet.Empty);
}

public closed record Legend : View.Component {
    internal static Option<Legend> Of(Option<ColorAxis> color, Option<Swatches> swatches) => color.Map(static axis => (Legend)new Ramp(axis)) | swatches.Map(static held => (Legend)held);

    // --- [CASES]

    public sealed record Swatches(Seq<Series> Series) : Legend {
        private static readonly Figure s_line = new Figure.Path([new Vector2(0f, 0.5f), new Vector2(1f, 0.5f)]);
        private static readonly Figure s_area = new Figure.Region();

        public Option<Selection> Shown { get; init; }
        public Option<Func<Edit<Selection>, IO<Unit>>> Toggled { get; init; }

        internal Selection Visible => Shown.IfNone(() => new Selection.Many(Series.Map(static held => held.Key).Distinct().Strict()));

        public override View Drawn(Context context) {
            Selection visible = Visible;
            Seq<Key> keys = Series.Map(static held => held.Key).Strict();
            return new Flex(PhysicalAxis.Vertical, Series.Map((held, ordinal) => (View)new Flex(PhysicalAxis.Horizontal,
                new Plotted(PlotPlane.Cartesian.Unit, new Pinned(PlotPlane.Cartesian.Unit.Center, new Mark(held.Figure switch {
                    Figure.Points points => new Figure.Points([new Vector2(0.5f)]) { Marker = points.Marker },
                    Figure.Path or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Label => s_line,
                    Figure.Region or Figure.Bars or Figure.Box or Figure.Field => s_area,
                }) {
                    Style = new(held.Role | Some(StyleRole.Series)) { Series = ColorAxis.Series(None, (uint)ordinal, held.Color, held.Value) },
                })) {
                    Style = new(StyleRole.Legend) { States = visible.Holds(held.Key) ? [] : [StyleState.Muted] },
                },
                new Text(held.Label) { Role = TypeRole.Label }) {
                Key = held.Key,
                Baseline = Baseline.Cap,
                Spoken = Accessible.Derived with { Label = held.Label },
            })) {
                Style = new(StyleRole.Panel),
                Behavior = Behavior.None with {
                    Part = Toggled.Map(edited => (Part)new Part.Choose(keys,
                        new Bound<Selection>(new Key.Path(keys), context.Format.Culture.TextInfo.Listed(Series.Map(static held => held.Label)), visible, edited))),
                },
            };
        }
    }

    public sealed record Ramp(ColorAxis Axis) : Legend {
        private static readonly Grips<AxisRange> s_filter = Grips.Fixed(AxisRange.Ends.Map(static end =>
            Lens<AxisRange, Vector2>.New(range => new Vector2(end.Get(range), 0.5f), to => range => end.Set(to.X, range))).Strict());

        private static readonly Mark s_strip =
            new(new Figure.Field(Marks.Steps, 1, new Samples(Generate.LinearSpacedMap(Marks.Steps, 0.5d / Marks.Steps, 1d - 0.5d / Marks.Steps, static at => (float)at)))) {
                Style = new(StyleRole.Well),
            };

        public override View Drawn(Context context) {
            PlotPlane.Track plane = new(PhysicalAxis.Horizontal, Axis.Axis);
            return new Plotted(plane, new Pinned(plane.Center, Axis.Filter.Match(
                Some: filter => new Part.Drag<AxisRange>(filter, s_filter).Drawn(plane, s_strip).Grown(),
                None: static () => s_strip))) {
                Guides = [new Guide(plane.Along)],
                Style = new(StyleRole.Legend) {
                    Rules = new(HashMap((StyleRole.Well, ViewStyle.Unpainted with { Fills = Seq<Material>(new Material.Solid(new ColorValue.Data())), Scale = Axis.Ramp }))),
                },
            }.Stretched(plane.Along);
        }
    }
}

public sealed record Brush(Bound<PlotPlane> Value) {
    internal View Drawn(PlotPlane plane) {
        PlotPlane brush = Value.Value.IfNone(plane);
        return new Part.Drag<PlotPlane>(Value, Grips.Fixed(brush.Dimensions.Bind(held => AxisRange.Ends.Map(end => End(plane, held.Along, end)))) with {
            Placed = (current, at, _) => Snapped(plane, current, at),
        }) { Ground = CursorShape.Crosshair }.Drawn(plane, new View.Mark(new Figure.Region {
            First = brush.Dimension(PhysicalAxis.Horizontal).Map(static axis => axis.Domain),
            Second = brush.Dimension(PhysicalAxis.Vertical).Map(static axis => axis.Domain),
        }) { Style = new(StyleRole.Selection) }).Grown();
    }

    private static Option<(PlotPlane Value, Key Key)> Snapped(PlotPlane plane, PlotPlane brush, Vector2 at)
        => brush.Dimensions.FoldM(brush, (current, free) =>
                from band in plane.Ruler(free.Along).Bands
                let under = free.Along.Of(at) - 0.5f
                from range in AxisRange.Validated(band.Edge(under, 0), band.Edge(under, 1)).ToOption()
                from next in current.WithDomain(free.Along, range)
                select next)
            .As()
            .Map(static banded => (banded, (Key)new Key.Ordinal(1u)));

    private static Lens<PlotPlane, Vector2> End(PlotPlane plane, PhysicalAxis along, Lens<AxisRange, float> end)
        => Lens<PlotPlane, Vector2>.New(
            brush => along.With(plane.Center, brush.Dimension(along).Map(axis => end.Get(axis.Domain)).IfNone(along.Of(plane.Center))),
            to => brush => brush.Dimension(along)
                .Bind(axis => brush.WithDomain(along, end.Set(plane.Ruler(along).Bands.Map(band => band.Edge(along.Of(to), 0)).IfNone(along.Of(to)), axis.Domain)))
                .IfNone(brush));
}

public sealed record Chart(params Seq<Series> Series) : View.Component {

    // --- [FACTS]

    private static readonly Func<Reach, Fin<Axis>> s_fitted = static reach => new Axis.Linear(reach.Rounded);

    public Option<PlotPlane> Plane { get; init; }
    public Look PlotStyle { get; init; } = new(StyleRole.Well);
    public Func<Reach, Fin<Axis>> X { get; init; } = s_fitted;
    public Func<Reach, Fin<Axis>> Y { get; init; } = s_fitted;
    public Option<Seq<Guide>> Guides { get; init; }
    public Stacking Stacking { get; init; } = Stacking.Overlap;
    public Option<ColorAxis> Color { get; init; }
    public bool ShowLegend { get; init; } = true;
    public UnitPoint LegendAlign { get; init; } = UnitPoint.TopTrailing;
    public Seq<Pinned> Annotations { get; init; }
    public Option<Brush> Brush { get; init; }
    public Option<Part> Interaction { get; init; }
    public Option<Bound<PlotPlane>> Navigation { get; init; }
    public Option<Func<Option<Vector2>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<Option<Nearest>, IO<Unit>>> Pointed { get; init; }
    public Option<Func<PlotPlane, Nearest, View>> Probe { get; init; }
    public Option<Selection> Shown { get; init; }
    public Option<Func<Edit<Selection>, IO<Unit>>> Toggled { get; init; }
    public Selection Selection { get; init; } = Selection.Unselected;
    public Option<Func<Edit<Selection>, IO<Unit>>> Selected { get; init; }

    public new Fin<PlotPlane> Fitted => Laid(Swatches.Visible).Map(static laid => laid.Plane);

    private Legend.Swatches Swatches => new(Series) { Shown = Shown, Toggled = Toggled };

    private Fin<(PlotPlane Plane, Seq<Series> Arranged)> Laid(Selection visible)
        => Plane.Map(plane => Stacking.Arranged(Series, plane).Map(arranged => (Plane: plane, Arranged: arranged))).IfNone(() =>
            from x in X(Reached(Series, PhysicalAxis.Horizontal, visible))
            from arranged in Stacking.Arranged(Series, new PlotPlane.Track(PhysicalAxis.Horizontal, x))
            from y in Y(Reached(arranged, PhysicalAxis.Vertical, visible))
            select (Plane: (PlotPlane)new PlotPlane.Cartesian(x, y), Arranged: arranged));

    private static Reach Reached(Seq<Series> series, PhysicalAxis along, Selection visible)
        => series.Filter(held => visible.Holds(held.Key)).Fold(Reach.Empty, (reach, held) => reach.Joined(held.Figure.Reached(along)));

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Legend.Swatches swatches = Swatches;
        return Laid(swatches.Visible).Map(laid => Charted(laid.Plane, laid.Arranged, swatches, context)).IfFail(Refused);
    }

    internal static View Refused(Error error) => new Text(error.Message) { Role = TypeRole.Note, Style = Look.None with { States = [StyleState.Refused] } };

    private View Charted(PlotPlane fitted, Seq<Series> arranged, Legend.Swatches swatches, Context context) {
        Option<Part.Navigate> navigation = Interaction.Bind(static part => part is Part.Navigate navigable ? Some(navigable) : None)
            || Navigation.Map(static bound => new Part.Navigate(bound));
        PlotPlane plane = navigation.Bind(static navigable => navigable.Plane.Value).IfNone(fitted);
        Selection visible = swatches.Visible;
        string title = context.Format.Culture.TextInfo.Listed(Series.Map(static held => held.Label));
        Seq<Key> keys = arranged.Filter(held => Shows(held, visible)).Map(static held => held.Key).Strict();
        Seq<Pinned> marks = arranged.Map((held, ordinal) => new Pinned(plane.Center, Marked(held, ordinal, Shows(held, visible)))).Strict();
        Seq<Pinned> interior = Annotations + Selected.Map(selected => Seq(new Pinned(plane.Center, new Plotted(plane, marks) {
            Behavior = Behavior.None with { Part = new Part.Choose(keys, new Bound<Selection>(new Key.Path(keys), title, Selection, selected)) },
        }.Grown()))).IfNone(marks)
            + arranged.Choose(static held => held.LabelAt.Map(at => new Pinned(at, new Text(held.Label) { Role = TypeRole.Label }) { Align = UnitPoint.Center }))
            + Brush.Map(brush => new Pinned(plane.Center, brush.Drawn(plane))).ToSeq();
        Seq<Guide> guides = Guides.IfNone(() => plane.Dimensions.Map(static held => new Guide(held.Along)));
        Option<Part.Drag> drag = Interaction.Bind(static part => part is Part.Drag held ? Some(held) : None);
        View plot = new Plotted(plane, drag.Map(held => Seq(new Pinned(plane.Center, held.Drawn(plane, new Plotted(plane, interior).Grown()).Grown())))
            .IfNone(interior)) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Style = PlotStyle with { Rules = ColorAxis.Sheet(Color).Combine(PlotStyle.Rules) },
            Behavior = Behavior.None with {
                Part = drag.IsSome ? None : Interaction.Filter(static part => part is not Part.Navigate) || navigation.Map<Part>(navigable => navigable with {
                    Plane = navigable.Plane with { Value = Some(plane), Default = navigable.Plane.Default || Some(fitted) },
                }),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = title, Chart = Described(plane, arranged.Filter(held => Shows(held, visible)), guides, title) },
            Guides = guides,
            Hovered = Hovered,
            Pointed = Pointed,
            Crosshair = Probe.Map<Func<Nearest, View>>(probe => nearest => probe(plane, nearest))
                || Some<Func<Nearest, View>>(nearest => Crossed(plane, arranged, nearest, context.Format)),
        };
        return Legend.Of(Color, Some(swatches).Filter(_ => Series.Count > 1 || Toggled.IsSome)).Filter(_ => ShowLegend)
            .Map(legend => (View)new Layers(plot, new Flex(PhysicalAxis.Vertical, legend) { Align = LegendAlign }.Grown()))
            .IfNone(plot);
    }

    private bool Shows(Series series, Selection visible) => visible.Holds(series.Key) && ColorAxis.Shows(Color, series.Value);

    private Mark Marked(Series series, int ordinal, bool shown)
        => new(series.Figure) {
            Key = series.Key,
            Inspect = shown,
            Spoken = Accessible.Derived with { Label = series.Label },
            Style = new(series.Role | Some(StyleRole.Series)) {
                Series = ColorAxis.Series(Color, (uint)ordinal, series.Color, series.Value),
                States = shown ? [] : [StyleState.Muted],
            },
        };

    private static View Crossed(PlotPlane plane, Seq<Series> arranged, Nearest nearest, QuantityFormat format) {
        Seq<(Series Series, (int Index, Vector2 Value) Datum)> read = arranged.Choose(held => nearest.Data.Find(held.Key).Map(datum => (Series: held, Datum: datum))).Strict();
        return read.Head.Map<View>(first => {
            Axis axis = plane.Ruler(PhysicalAxis.Horizontal);
            float x = first.Datum.Value.X;
            bool trailing = axis.Fraction(x) < 0.5f;
            Vector2 corner = new(axis.Value(trailing ? 0.98f : 0.02f), plane.Value(PhysicalAxis.Vertical, 0.96f));
            return new Plotted(plane, new Pinned(plane.Center, new Mark(new Figure.Grid(PhysicalAxis.Horizontal) { Ticks = Seq((Value: x, Major: true)) }) {
                Style = new(StyleRole.Crosshair),
            }), new Pinned(corner, new Flex(PhysicalAxis.Vertical, read.Map(held => (View)new Flex(PhysicalAxis.Horizontal,
                new Text(held.Series.Label) { Role = TypeRole.Label },
                new Text(held.Series.Figure.Spoken(plane, held.Datum, format)) { Role = TypeRole.Value }) { Baseline = Baseline.Cap })) {
                Style = new(StyleRole.Readout),
            }) { Align = trailing ? UnitPoint.TopTrailing : UnitPoint.Start }).Grown();
        }).IfNone(static () => new Layers());
    }

    private static ChartDescription Described(PlotPlane plane, Seq<Series> arranged, Seq<Guide> guides, string title)
        => new(title,
            plane.Dimensions.Map(held => new AxisDescription(guides
                .Filter(guide => guide.Along == held.Along).Choose(static guide => guide.Title).Head, held.Axis) { Along = held.Along }),
            arranged.Map(static held => new SeriesDescription(held.Label, held.Figure)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Charts {
    public static View Histogram(params Seq<(string Label, Seq<double> Values)> series) => Overlaid(series, static (label, samples) => Series.Histogram(new Key.Named(label), label, samples));

    public static View Line(params Seq<(string Label, Seq<double> Values)> series) => Overlaid(series, static (label, samples) => new Series(label, new Figure.Curve(samples)));

    private static View Overlaid(Seq<(string Label, Seq<double> Values)> series, Func<string, Samples, Fin<Series>> plotted)
        => series.Traverse(held => plotted(held.Label, Sampled(held.Values))).As().Match(Succ: static made => new Chart(made), Fail: Chart.Refused);

    private static Samples Sampled(Seq<double> values) {
        float[] narrowed = new float[values.Count];
        TensorPrimitives.ConvertTruncating(values.AsSpan(), narrowed.AsSpan());
        return new Samples(narrowed);
    }
}
