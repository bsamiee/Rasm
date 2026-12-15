using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using Rasm.UI.Typography;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Brush(Bound<PlotPlane> Value) {
    internal View Drawn(PlotPlane plane) {
        PlotPlane brush = Value.Value.IfNone(plane);
        return new Part.Drag<PlotPlane>(Value, Grips.Fixed(brush.Dimensions.Bind(held => AxisRange.Ends.Map(end => End(plane, held.Along, end)))) with {
            Placed = (current, at, _) => Snapped(plane, current, at),
        }) { Ground = CursorShape.Crosshair }.Drawn(plane, new View.Mark(new Figure.Region {
            First = brush.Dimension(PhysicalAxis.Horizontal).Map(static axis => axis.Domain),
            Second = brush.Dimension(PhysicalAxis.Vertical).Map(static axis => axis.Domain),
        }) { Style = new(StyleRole.Selection) });
    }

    private static Option<(PlotPlane Value, Key Key)> Snapped(PlotPlane plane, PlotPlane brush, Vector2 at)
        => brush.Dimensions.FoldM(brush, (current, free) =>
                from band in Banded(plane, free.Along)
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
                .Bind(axis => brush.WithDomain(along, end.Set(Banded(plane, along).Map(band => band.Edge(along.Of(to), 0)).IfNone(along.Of(to)), axis.Domain)))
                .IfNone(brush));

    private static Option<Axis.Band> Banded(PlotPlane plane, PhysicalAxis along)
        => plane.Dimension(along).Bind(static axis => axis switch {
            Axis.Band band => Some(band),
            Axis.Linear or Axis.SymLog or Axis.Log or Axis.Time or Axis.Warped or Axis.Periodic => Option<Axis.Band>.None,
        });
}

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

    public Fin<PlotPlane> Fitted => Laid(Swatches.Visible).Map(static laid => laid.Plane);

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

    internal static View Refused(Error error) => new View.Text(error.Message) { Role = TypeRole.Note, Style = Style.None with { States = [StyleState.Refused] } };

    private View Charted(PlotPlane plane, Seq<Series> arranged, Legend.Swatches swatches, Context context) {
        Selection visible = swatches.Visible;
        string title = context.Format.Culture.TextInfo.Listed(Series.Map(static held => held.Label));
        Seq<Key> keys = arranged.Map(static held => held.Key);
        Seq<Pinned> marks = arranged.Map((held, ordinal) => new Pinned(plane.Center, Marked(held, ordinal, visible.Holds(held.Key)))).Strict();
        View plot = new View.Plotted(plane,
            Selected.Map(selected => Seq(new Pinned(plane.Center, new View.Plotted(plane, marks) {
                Behavior = Behavior.None with { Part = new Part.Choose(keys, new Bound<Selection>(new Key.Path(keys), title, Selection, selected)) },
            }.Grown))).IfNone(marks)
            + arranged.Choose(static held => held.LabelAt.Map(at => new Pinned(at, new View.Text(held.Label) { Role = TypeRole.Label }) { Align = UnitPoint.Center }))
            + Brush.Map(brush => new Pinned(plane.Center, brush.Drawn(plane))).ToSeq()) {
            Sizing = BoxSizing.Content with { Width = Layout.Sizing.Fill },
            Style = new(StyleRole.Well) { Rules = ColorAxis.Sheet(Color) },
            Behavior = Behavior.None with { Part = Navigation.Map(static bound => (Part)new Part.Navigate(bound)) },
            Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = title, Chart = Described(plane, arranged, title) },
            Guides = Guides.IfNone(() => plane.Dimensions.Map(static held => new Guide(held.Along))),
            Pointed = Pointed,
            Crosshair = Some<Func<Nearest, View>>(nearest => Crossed(plane, arranged, nearest, context.Format)),
        };
        return Legend.Of(Color, Some(swatches).Filter(_ => Series.Count > 1 || Toggled.IsSome))
            .Map(legend => (View)new View.Layers(plot, new View.Stack(PhysicalAxis.Vertical, legend) { Align = LegendAlign }.Grown))
            .IfNone(plot);
    }

    private View Marked(Series series, int ordinal, bool shown)
        => new View.Mark(series.Figure) {
            Key = series.Key,
            Style = new(series.Role | Some(StyleRole.Series)) {
                Series = ColorAxis.Series(Color, (uint)ordinal, series.Color, series.Value),
                States = shown && ColorAxis.Shows(Color, series.Value) ? [] : [StyleState.Disabled],
            },
        };

    private static View Crossed(PlotPlane plane, Seq<Series> arranged, Nearest nearest, QuantityFormat format) {
        AxisRange across = plane.Ruler(PhysicalAxis.Vertical).Domain;
        Seq<(Series Series, Datum Datum)> read = arranged.Choose(held => nearest.Data.Find(held.Key).Map(datum => (Series: held, Datum: datum))).Strict();
        return new View.Plotted(plane,
            read.Map(static held => held.Datum.Value.X).Distinct().Map(at =>
                new Pinned(plane.Center, new View.Mark(new Figure.Path([new Vector2(at, across.From), new Vector2(at, across.To)])) { Style = new(StyleRole.Crosshair) }))
            + read.Head.Map(first => new Pinned(first.Datum.Value, new View.Stack(PhysicalAxis.Vertical, read.Map(held => (View)new View.Stack(PhysicalAxis.Horizontal,
                new View.Text(held.Series.Label) { Role = TypeRole.Label },
                new View.Text(plane.Spoken(held.Datum.Value, format))))) { Style = new(StyleRole.Readout) })).ToSeq()).Grown;
    }

    private ChartDescription Described(PlotPlane plane, Seq<Series> arranged, string title)
        => new(title,
            plane.Dimensions.Map(held => new AxisDescription(Guides.ToSeq().Flatten().Filter(guide => guide.Along == held.Along).Choose(static guide => guide.Title).Head, held.Axis)),
            arranged.Map(static held => new SeriesDescription(held.Label, held.Figure)));
}
