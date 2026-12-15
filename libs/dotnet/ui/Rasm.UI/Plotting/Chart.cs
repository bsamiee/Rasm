using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using Rasm.UI.Typography;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Chart(params Seq<Series> Series) : View.Component {

    // --- [FACTS]

    private static readonly Func<Reach, Fin<Axis>> s_fitted = static reach => new Axis.Linear(reach.Rounded);

    public Option<PlotPlane> Plane { get; init; }
    public Func<Reach, Fin<Axis>> X { get; init; } = s_fitted;
    public Func<Reach, Fin<Axis>> Y { get; init; } = s_fitted;
    public Option<Seq<Guide>> Guides { get; init; }
    public Stacking Stacking { get; init; } = Stacking.Overlap;
    public Option<ColorAxis> Color { get; init; }
    public UnitPoint LegendAlign { get; init; } = new(Fraction.MaxValue, Fraction.MinValue);
    public Option<Brush> Brush { get; init; }
    public Option<Bound<PlotPlane>> Navigation { get; init; }
    public Option<Func<Option<Nearest>, IO<Unit>>> Pointed { get; init; }
    public Option<Selection> Shown { get; init; }
    public Option<Func<Edit<Selection>, IO<Unit>>> Toggled { get; init; }
    public Selection Selection { get; init; } = Selection.Unselected;
    public Option<Func<Edit<Selection>, IO<Unit>>> Selected { get; init; }

    public Fin<PlotPlane> Fitted => Laid.Map(static laid => laid.Plane);

    private Legend.Swatches Swatches => new(Series) { Shown = Shown, Toggled = Toggled };

    private Fin<(PlotPlane Plane, Seq<Series> Arranged)> Laid
        => Plane.Match(
            Some: plane => Stacking.Arranged(Series, plane).Map(arranged => (plane, arranged)),
            None: () => from x in X(Reached(Series, PhysicalAxis.Horizontal))
                        from arranged in Stacking.Arranged(Series, new PlotPlane.Track(PhysicalAxis.Horizontal, x))
                        from y in Y(Reached(arranged, PhysicalAxis.Vertical))
                        select ((PlotPlane)new PlotPlane.Cartesian(x, y), arranged));

    private Reach Reached(Seq<Series> series, PhysicalAxis along) {
        Selection visible = Swatches.Visible;
        return series.Filter(held => visible.Holds(held.Key)).Fold(Reach.Empty, (reach, held) => reach.Joined(held.Figure.Reached(along)));
    }

    // --- [DRAWING]

    public override View Drawn(Context context) => Laid.Match(Succ: laid => Charted(laid.Plane, laid.Arranged, context), Fail: Refused);

    internal static View Refused(Error error) => new View.Text(error.Message) { Role = TypeRole.Note, Style = Style.None with { States = [StyleState.Refused] } };

    private View Charted(PlotPlane plane, Seq<Series> arranged, Context context) {
        Legend.Swatches swatches = Swatches;
        Selection visible = swatches.Visible;
        string title = context.Format.Culture.TextInfo.Listed(Series.Map(static held => held.Label));
        Seq<Key> keys = arranged.Map(static held => held.Key).Strict();
        Seq<Pinned> marks = arranged.Map((held, index) => new Pinned(plane.Center, Marked(held, index, visible.Holds(held.Key)))).Strict();
        Seq<Pinned> layered = Selected.Match(
            Some: selected => Seq(new Pinned(plane.Center, new View.Plotted(plane, marks) {
                Behavior = Behavior.None with { Part = new Part.Choose(keys, new Bound<Selection>(new Key.Path(keys), title, Selection, selected)) },
            }.Grown)),
            None: () => marks);
        View plot = new View.Plotted(plane, layered + arranged.Choose(static held => Labeled(held)) + Brush.Map(brush => new Pinned(plane.Center, brush.Drawn(plane))).ToSeq()) {
            Sizing = BoxSizing.Content with { Width = Layout.Sizing.Fill },
            Style = new(StyleRole.Well) { Rules = ColorAxis.Sheet(Color) },
            Behavior = Behavior.None with { Part = Navigation.Map(static bound => (Part)new Part.Navigate(bound)) },
            Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = title, Chart = Described(plane, arranged, title) },
            Guides = Guides.IfNone(() => plane.Dimensions.Map(static held => new Guide(held.Along))),
            Pointed = Pointed,
            Crosshair = Some<Func<Nearest, View>>(nearest => Crossed(plane, nearest, toHashMap(arranged.Map(static held => (held.Key, held))), context.Format)),
        };
        return Legend.Of(Color, Some(swatches).Filter(_ => Series.Count > 1 || Toggled.IsSome)).Match(
            Some: legend => new View.Layers(plot, new View.Stack(PhysicalAxis.Vertical, legend) { Align = LegendAlign }.Grown),
            None: () => plot);
    }

    private View Marked(Series series, int ordinal, bool shown)
        => new View.Mark(series.Figure) {
            Key = series.Key,
            Style = new(series.Role | Some(StyleRole.Series)) {
                Series = ColorAxis.Series(Color, (uint)ordinal, series.Color, series.Value),
                States = shown && ColorAxis.Shows(Color, series.Value) ? [] : [StyleState.Disabled],
            },
        };

    private static Option<Pinned> Labeled(Series series) => series.LabelAt.Map(at => new Pinned(at, new View.Text(series.Label) { Role = TypeRole.Label }));

    private static View Crossed(PlotPlane plane, Nearest nearest, HashMap<Key, Series> keyed, QuantityFormat format)
        => Read(plane, toSeq<(Key Key, Datum Value)>(nearest.Data).Choose(held => keyed.Find(held.Key).Map(series => (Series: series, Datum: held.Value))).Strict(),
            plane.Ruler(PhysicalAxis.Vertical).Domain, format);

    private static View Read(PlotPlane plane, Seq<(Series Series, Datum Datum)> read, AxisRange across, QuantityFormat format)
        => new View.Plotted(plane,
            read.Map(static held => held.Datum.Value.X).Distinct().Map(at =>
                new Pinned(plane.Center, new View.Mark(new Figure.Path([new Vector2(at, across.From), new Vector2(at, across.To)])) { Style = new(StyleRole.Crosshair) }))
            + read.Head.Map(first => new Pinned(first.Datum.Value, new View.Stack(PhysicalAxis.Vertical, read.Map(held => (View)new View.Stack(PhysicalAxis.Horizontal,
                new View.Text(held.Series.Label) { Role = TypeRole.Label },
                new View.Text(plane.Spoken(held.Datum.Value, format))))) { Style = new(StyleRole.Readout) })).ToSeq()).Grown;

    private ChartDescription Described(PlotPlane plane, Seq<Series> arranged, string title)
        => new(title,
            plane.Dimensions.Map(held => new AxisDescription(Guides.ToSeq().Flatten().Filter(guide => guide.Along == held.Along).Choose(static guide => guide.Title).Head, held.Axis)),
            arranged.Map(static held => new SeriesDescription(held.Label, held.Figure)));
}
