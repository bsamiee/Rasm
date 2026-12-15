using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Series<T>(Key Key, string Name, Content<Seq<T>> Entities, Func<T, View> Face) where T : notnull {
    public bool Visible { get; init; } = true;
    public Fraction Opacity { get; init; } = Fraction.MaxValue;
    public Option<Figure> Legend { get; init; }
    public Option<ColorValue> Color { get; init; }
}

public closed record ViewerTool {
    public sealed record Select : ViewerTool;

    public sealed record Pan : ViewerTool;

    public sealed record Measure(Bound<Seq<Vector2>> Points) : ViewerTool {
        public bool Closed { get; init; }
    }

    public sealed record Region(Bound<PlotPlane> Brush) : ViewerTool;

    public sealed record Mark(ImageMark Of) : ViewerTool;
}

public sealed record SeriesViewer<T>(Part.Navigate Navigation, Seq<Series<T>> Series, Func<T, Key> Identity) : View.Component where T : notnull {

    // --- [STATE]

    public ViewerTool Tool { get; init; } = new ViewerTool.Select();
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Bound<Selection>> Shown { get; init; }
    public Option<Func<T, View>> Tip { get; init; }
    public HashSet<Key> Hidden { get; init; }
    public HashSet<Key> Isolated { get; init; }
    public bool Ghosted { get; init; }
    public Option<ColorAxis> Color { get; init; }
    public Option<Func<T, double>> Value { get; init; }
    public Option<Bound<AxisRange>> Window { get; init; }
    public Seq<(string Name, PlotPlane Plane)> Saved { get; init; }
    public Option<Vector2> Pointer { get; init; }
    public Option<Func<Option<Vector2>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<Option<Nearest>, IO<Unit>>> Pointed { get; init; }
    public Seq<View> Controls { get; init; }
    public bool Minimap { get; init; }
    public bool Ruler { get; init; }
    public Func<Vector2, Vector2, float> Distance { get; init; } = Vector2.Distance;
    public Option<string> DistanceUnit { get; init; }

    private Option<ColorAxis> Mapped => Color.Map(axis => Window.Bind(static window => window.Value).Bind(axis.Axis.WithDomain).Map(windowed => axis with { Axis = windowed }).IfNone(axis));

    // --- [DRAWING]

    public override View Drawn(Context context)
        => (Navigation.Plane.Value || Navigation.Plane.Default).Match(
            Some: view => Viewed(context, view, Layered(Ordered.Filter(held => Visible(held.Series)).Strict(), Mapped)),
            None: () => new View.Layers { Style = new(StyleRole.Well) });

    private View Viewed(Context context, PlotPlane view, Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> layers)
        => new View.Layers(Plotted(context, view, layers), Huds(context, view, layers)).Grown;

    private View Plotted(Context context, PlotPlane view, Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> layers)
        => new View.Plotted(view, Seq(new Pinned(view.Center, Entities(view, layers)))
            + Overlay(context, view).Map(overlay => new Pinned(view.Center, overlay)).ToSeq()) {
            Style = new(StyleRole.Well) { Rules = ColorAxis.Sheet(Mapped) },
            Behavior = Behavior.None with { Part = Navigation },
            Hovered = Hovered,
            Pointed = Pointed,
            Crosshair = Tip.Map(tip => Tipped(view, tip, layers)),
            Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = context.Format.Culture.TextInfo.Listed(layers.Map(static layer => layer.Series.Name)) },
        }.Grown;

    private View Entities(PlotPlane plane, Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> layers)
        => Tool switch {
            ViewerTool.Select => Chosen.Map(chosen => new Part.Choose(layers.Bind(static layer => layer.Members).Map(static member => member.Key), chosen).Drawn(member => Stacked(plane, layers, member)))
                .IfNone(() => Stacked(plane, layers, static (face, _) => face)),
            ViewerTool.Pan or ViewerTool.Measure or ViewerTool.Region or ViewerTool.Mark => Stacked(plane, layers, static (face, _) => face),
        };

    private static View Stacked(PlotPlane plane, Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> layers, Func<View, Key, View> drawn)
        => new View.Plotted(plane, layers.Map(layer => new Pinned(plane.Center, new View.Plotted(plane, layer.Members.Map(member => new Pinned(plane.Center, drawn(member.View, member.Key)))) {
            Style = Style.None with { Opacity = layer.Series.Opacity, States = layer.Series.Entities.States },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = layer.Series.Name },
        }.Grown))).Grown;

    private Option<View> Overlay(Context context, PlotPlane view)
        => Tool switch {
            ViewerTool.Select or ViewerTool.Pan => None,
            ViewerTool.Measure measure => Some(new Part.Drag<Seq<Vector2>>(measure.Points, Grips.Indexed(Lens.identity<Seq<Vector2>>())).Drawn(view,
                measure.Points.Value.Map(points => (View)new View.Mark(new Figure.Path(points) { Closed = measure.Closed }) { Style = new(StyleRole.Crosshair) }).ToSeq()
                + Ruled(view).ToSeq().Bind(axis => measure.Points.Value.ToSeq().Bind(points => Segments(points, measure.Closed).Map(ends =>
                    (View)new View.Mark(new Figure.Label(new Figure.Path([ends.From, ends.To]), [axis.Spoken(Distance(ends.From, ends.To), context.Format)])) { Style = new(StyleRole.Label) }))))),
            ViewerTool.Region region => Some(new Brush(region.Brush).Drawn(view)),
            ViewerTool.Mark mark => Some(mark.Of.Drawn(Extent)),
        };

    private static Seq<(Vector2 From, Vector2 To)> Segments(Seq<Vector2> points, bool closed)
        => toSeq((closed ? points + points.Head.ToSeq() : points).AsEnumerable().Pairwise(static (from, to) => (From: from, To: to)));

    private Func<Nearest, View> Tipped(PlotPlane view, Func<T, View> tip, Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> layers)
        => nearest => new View.Plotted(view, toSeq(nearest.Data).Choose(held => layers.Bind(static layer => layer.Members).Find(member => member.Key == held.Key)
            .Map(member => new Pinned(held.Datum.Value, new View.Stack(PhysicalAxis.Vertical, tip(member.Entity)) { Style = new(StyleRole.Tooltip) })))).Grown;

    // --- [HUD]

    private View Huds(Context context, PlotPlane view, Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> layers)
        => new View.Stack(PhysicalAxis.Vertical,
            Corners(Cluster(Controls + Views(context).ToSeq() + Series.Choose(static series => series.Entities switch {
                Content<Seq<T>>.Pending pending => Some<View>(new ProgressIndicator(pending.Work.IfNone(new Progress.Waiting())) { Form = ProgressStyle.Ring }),
                Content<Seq<T>>.Ready or Content<Seq<T>>.Empty or Content<Seq<T>>.Failed => None,
            })), Some(Navigation.Zooms)),
            new View.Layers().Grown,
            Corners(Cluster(Pointer.Map(at => (View)new View.Text(view.Spoken(at, context.Format)) { Style = new(StyleRole.Readout) }).ToSeq()), Cluster(Legended.ToSeq() + Overview(context, view, layers).ToSeq())),
            Ruled(view).Filter(_ => Ruler).Map(Scale).IfNone(() => new View.Layers())).Grown;

    private Option<View> Views(Context context)
        => Saved.IsEmpty
            ? None
            : Some<View>(new Choice<PlotPlane>(new Chosen<PlotPlane>.One(Navigation.Plane)) {
                Offered = Saved.Map(static saved => saved.Plane),
                Face = plane => new Item<PlotPlane>(Saved.Find(saved => saved.Plane == plane).Map(static saved => saved.Name).IfNone(() => plane.Spoken(plane.Center, context.Format))),
            });

    private Option<View> Legended
        => Legend.Of(Color.Map(axis => axis with { Filter = Window || axis.Filter }), Series.Choose(static series => series.Legend.Map(figure => new Plotting.Series(series.Key, series.Name, figure) { Color = series.Color })) switch {
            { IsEmpty: true } => None,
            var keyed => Some(new Legend.Swatches(keyed) {
                Shown = Some(Toggled),
                Toggled = Shown.Filter(static shown => shown.Settable).Map(static shown => shown.Edited),
            }),
        }).Map(static legend => (View)legend);

    private Option<View> Overview(Context context, PlotPlane view, Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> layers)
        => Minimap
            ? Some(Navigation.Overview(Stacked(Navigation.Plane.Default.IfNone(view), layers, static (face, _) => face)) with {
                Style = new(StyleRole.Well) { Rules = ColorAxis.Sheet(Mapped) },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Image,
                    Label = context.Format.Culture.TextInfo.Listed(AxisRange.Ends.Map(end => view.Spoken(view.Dimensions.Fold(Vector2.Zero, (at, held) => held.Along.With(at, end.Get(held.Axis.Domain))), context.Format))),
                },
            })
            : None;

    private Option<Axis> Ruled(PlotPlane view)
        => from across in view.Dimension(PhysicalAxis.Horizontal)
           from range in AxisRange.Validated(0f, Distance(view.Value(new SKPoint(0f, 0.5f)), view.Value(new SKPoint(1f, 0.5f)))).ToOption()
           select (Axis)new Axis.Linear(range) { Quantity = DistanceUnit.Map(static unit => (Quantity)new Quantity.Number { Suffix = unit }) || across.Quantity };

    private static View Scale(Axis axis)
        => new View.Plotted(new PlotPlane.Track(PhysicalAxis.Horizontal, axis), new Pinned(Vector2.Zero, new View.Mark(new Figure.Region()) { Style = new(StyleRole.Track) })) {
            Style = new(StyleRole.Hud),
            Guides = [new Guide(PhysicalAxis.Horizontal)],
        }.Stretched(PhysicalAxis.Horizontal);

    private static Option<View> Cluster(Seq<View> members) => members.IsEmpty ? None : Some<View>(new View.Stack(PhysicalAxis.Vertical, members) { Style = new(StyleRole.Hud) });

    private static View Corners(Option<View> start, Option<View> end)
        => new View.Stack(PhysicalAxis.Horizontal, start.ToSeq() + Seq(new View.Layers().Stretched(PhysicalAxis.Horizontal)) + end.ToSeq()).Stretched(PhysicalAxis.Horizontal);

    // --- [READS]

    private Vector2 Extent
        => Navigation.Plane.Default.Map(static rest => rest.Dimensions.Fold(Vector2.One, static (extent, dimension) => dimension.Along.With(extent, float.Abs(dimension.Axis.Domain.Span)))).IfNone(Vector2.One);

    private Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> Layered(Seq<(Series<T> Series, uint Ordinal)> shown, Option<ColorAxis> mapped)
        => shown.Rev().Map(held => (held.Series, held.Series.Entities.Current.ToSeq().Flatten().Choose(entity => Placed(held.Series, held.Ordinal, entity, mapped, Identity(entity), Value.Map(read => read(entity)))))).Strict();

    private Option<(Key Key, T Entity, View View)> Placed(Series<T> series, uint ordinal, T entity, Option<ColorAxis> mapped, Key key, Option<double> value)
        => Marked(key, value).Map(states => (key, entity, Faced(series.Face(entity), ColorAxis.Series(mapped, ordinal, series.Color, value), key, states)));

    private Option<HashSet<StyleState>> Marked(Key key, Option<double> value)
        => (Present: !Hidden.Contains(key) && (Isolated.IsEmpty || Isolated.Contains(key)) && ColorAxis.Shows(Color, value), Ghost: Ghosted && !Hidden.Contains(key)) switch {
            (true, _) => Some<HashSet<StyleState>>([]),
            (false, true) => Some<HashSet<StyleState>>([StyleState.Disabled]),
            (false, false) => None,
        };

    private static View Faced(View face, DataSeries data, Key key, HashSet<StyleState> states)
        => face with { Key = key, Style = face.Style with { Role = face.Style.Role | Some(StyleRole.Series), Series = data, States = face.Style.States + states } };

    private Selection Toggled => Shown.Bind(static shown => shown.Value).IfNone(() => new Selection.Many(toHashSet(Series.Filter(static series => series.Visible).Map(static series => series.Key))));

    private bool Visible(Series<T> series) => series.Visible && (series.Legend.IsNone || Toggled.Holds(series.Key));

    private Seq<(Series<T> Series, uint Ordinal)> Ordered => Ordinals(Series.Scan(0u, static (count, series) => series.Legend.IsSome ? count + 1u : count).Strict());

    private Seq<(Series<T> Series, uint Ordinal)> Ordinals(Seq<uint> before)
        => Series.Zip(before, static (series, prior) => (Series: series, Prior: prior)).Map((held, index) => (held.Series, Ordinal: held.Series.Legend.IsSome ? held.Prior : before.Last.IfNone(0u) + (uint)index));
}
