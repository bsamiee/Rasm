using System.Numerics;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Presentation.Controls;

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

    public sealed record Mark(ImageMark Of) : ViewerTool {
        public ImageRules Rules { get; init; } = new();
    }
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
    public Option<PlotChannel> Channel { get; init; }
    public Option<Bound<Option<PlotProbe>>> LinkedProbe { get; init; }
    public Option<Bound<Option<LinkedBrush>>> LinkedRange { get; init; }
    public Option<Seq<Guide>> Guides { get; init; }
    public Option<Axis> SecondaryX { get; init; }
    public Option<Axis> SecondaryY { get; init; }
    public Seq<View> Controls { get; init; }
    public bool Minimap { get; init; }
    public bool Ruler { get; init; }
    public Func<Vector2, Vector2, float> Distance { get; init; } = Vector2.Distance;
    public Option<string> DistanceUnit { get; init; }

    private Option<ColorAxis> Mapped => Color.Map(axis => Window.Bind(static window => window.Value).Bind(axis.Axis.WithDomain).Map(windowed => axis with { Axis = windowed }).IfNone(axis));

    // --- [DRAWING]

    public override View Drawn(Context context)
        => (Navigation.Plane.Value || Navigation.Plane.Default).Match(
            Some: view => Viewed(context, view, Layered(
                Ordinals(Series.Scan(0u, static (count, series) => series.Legend.IsSome ? count + 1u : count).Strict()).Filter(held => Visible(held.Series)).Strict(),
                Mapped)),
            None: () => new Layers { Style = new(StyleRole.Well) });

    private View Viewed(Context context, PlotPlane view, Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> layers)
        => new Layers(
            new Chart([]) {
                Title = context.Format.Culture.TextInfo.Listed(layers.Map(static layer => layer.Series.Name)),
                Plane = view,
                PlotStyle = new(StyleRole.Well),
                Color = Mapped,
                ShowLegend = false,
                Guides = Guides.IfNone([]),
                SecondaryX = SecondaryX,
                SecondaryY = SecondaryY,
                Channel = Channel,
                LinkedProbe = LinkedProbe,
                LinkedRange = LinkedRange,
                Interaction = Navigation,
                Brush = Tool is ViewerTool.Region region ? new Brush(region.Brush) : None,
                Annotations = Seq(new Pinned(view.Center, Entities(view, layers))) + Overlay(context, view).ToSeq(),
                Hovered = Hovered,
                Pointed = Pointed,
                Probe = Tip.Map<Func<PlotPlane, Nearest, View>>(tip => (plane, nearest) => Tipped(plane, tip, layers)(nearest)),
            }.Grown(),
            new Flex(PhysicalAxis.Vertical,
                Seq(Corners(Cluster(Controls + Views(context).ToSeq() + Series.Choose(static series => series.Entities switch {
                    Content<Seq<T>>.Pending pending => Some<View>(new ProgressIndicator(pending.Work.IfNone(new Progress.Waiting())) { Form = ControlForm.Gauge }),
                    Content<Seq<T>>.Ready or Content<Seq<T>>.Empty or Content<Seq<T>>.Failed => None,
                })), Some(Navigation.Zooms)),
                    new Layers().Grown(),
                    Corners(Cluster(Pointer.Map(at => (View)new Text(view.Spoken(at, context.Format)) { Style = new(StyleRole.Readout) }).ToSeq()),
                        Cluster(Legended.ToSeq() + Overview(context, view, layers).ToSeq())))
                + (Ruler
                    ? Ruled(view).Map(static axis => new Plotted(new PlotPlane.Track(PhysicalAxis.Horizontal, axis),
                        new Pinned(Vector2.Zero, new Mark(new Figure.Region()) { Style = new(StyleRole.Track) })) {
                        Style = new(StyleRole.Hud),
                        Guides = [new Guide(PhysicalAxis.Horizontal)],
                    }.Stretched(PhysicalAxis.Horizontal)).ToSeq()
                    : [])).Grown()).Grown();

    private View Entities(PlotPlane plane, Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> layers)
        => Tool switch {
            ViewerTool.Select => Chosen.Map(chosen => new Part.Choose(layers.Bind(static layer => layer.Members)
                .Map(static member => member.Key), chosen).Drawn(member => Stacked(plane, layers, member)))
                .IfNone(() => Stacked(plane, layers, static (face, _) => face)),
            ViewerTool.Pan or ViewerTool.Measure or ViewerTool.Region or ViewerTool.Mark => Stacked(plane, layers, static (face, _) => face),
        };

    private static View Stacked(PlotPlane plane, Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> layers, Func<View, Key, View> drawn)
        => new Plotted(plane, layers.Map(layer => new Pinned(plane.Center,
            new Plotted(plane, layer.Members.Map(member => new Pinned(plane.Center, drawn(member.View, member.Key)))) {
                Style = Look.None with { Opacity = layer.Series.Opacity, States = layer.Series.Entities.States },
                Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = layer.Series.Name },
            }.Grown()))).Grown();

    private Option<Pinned> Overlay(Context context, PlotPlane view)
        => Tool switch {
            ViewerTool.Select or ViewerTool.Pan or ViewerTool.Region => None,
            ViewerTool.Measure measure => new Pinned(view.Center, new Part.Drag<Seq<Vector2>>(measure.Points, Grips.Indexed(Lens.identity<Seq<Vector2>>())).Drawn(view,
                measure.Points.Value.Map(points => (View)new Mark(new Figure.Path(points) { Closed = measure.Closed }) { Style = new(StyleRole.Crosshair) }).ToSeq()
                + Ruled(view).ToSeq().Bind(axis => measure.Points.Value.ToSeq().Bind(points => Segments(points, measure.Closed).Map(ends =>
                    (View)new Mark(new Figure.Label(new Figure.Path([ends.From, ends.To]),
                        [axis.Spoken(Distance(ends.From, ends.To), context.Format)])) { Style = new(StyleRole.Label) })))).Grown()),
            ViewerTool.Mark mark => Covered(mark, Navigation.Plane.Default.IfNone(view)),
        };

    private static Pinned Covered(ViewerTool.Mark mark, PlotPlane rest) {
        (Vector2 low, Vector2 extent) = rest.Dimensions.Fold((Low: Vector2.Zero, Extent: Vector2.One), static (area, dimension) =>
            (dimension.Along.With(area.Low, dimension.Axis.Domain.Low), dimension.Along.With(area.Extent, float.Abs(dimension.Axis.Domain.Span))));
        return new Pinned(low, mark.Of.Drawn(extent, mark.Rules)) { Span = extent };
    }

    private static Seq<(Vector2 From, Vector2 To)> Segments(Seq<Vector2> points, bool closed)
        => toSeq((closed && points.Count > 2 ? points + points.Head.ToSeq() : points).Window(2, static ends => (From: ends[0], To: ends[1])));

    private static Func<Nearest, View> Tipped(PlotPlane view, Func<T, View> tip, Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> layers) {
        HashMap<Key, T> entities = toHashMap(layers.Bind(static layer => layer.Members).Map(static member => (member.Key, member.Entity)));
        return nearest => {
            Seq<(Vector2 At, View Card)> cards = toSeq(nearest.Data.Map((key, datum) => entities.Find(key)
                .Map(entity => (At: view.Constrained(datum.Value), Card: (View)new Flex(PhysicalAxis.Vertical, tip(entity)) { Style = new(StyleRole.Tooltip) }))).Values).Somes().Strict();
            return view is PlotPlane.Polar or PlotPlane.Track
                ? cards.Head.Map(first => new Flex(PhysicalAxis.Vertical, cards.Map(static card => card.Card)) { Align = view.ReadoutAlign(first.At) }.Grown()).IfNone(static () => new Layers())
                : new Plotted(view, cards.Map(static card => new Pinned(card.At, card.Card) { Align = UnitPoint.Center })).Grown();
        };
    }

    // --- [HUD]

    private Option<View> Views(Context context)
        => Saved.IsEmpty
            ? None
            : Some<View>(new Choice<PlotPlane>(new Chosen<PlotPlane>.One(Navigation.Plane)) {
                Offered = Saved.Map(static saved => saved.Plane),
                Face = plane => new Item<PlotPlane>(Saved.Find(saved => saved.Plane == plane)
                    .Map(static saved => saved.Name).IfNone(() => plane.Spoken(plane.Center, context.Format))),
            });

    private Option<View> Legended
        => Legend.Of(Color.Map(axis => axis with { Filter = Window || axis.Filter }), Series.Choose(static series =>
            series.Legend.Map(figure => new Series(series.Key, series.Name, figure) { Color = series.Color })) switch {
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
                    Label = context.Format.Culture.TextInfo.Listed(AxisRange.Ends.Map(end =>
                        view.Spoken(view.Dimensions.Fold(Vector2.Zero, (at, held) => held.Along.With(at, end.Get(held.Axis.Domain))), context.Format))),
                },
            })
            : None;

    private Option<Axis> Ruled(PlotPlane view)
        => from across in view.Dimension(PhysicalAxis.Horizontal)
           from range in AxisRange.Validated(0f, Distance(view.Value(new SKPoint(0f, 0.5f)), view.Value(new SKPoint(1f, 0.5f)))).ToOption()
           select (Axis)new Axis.Linear(range) { Notation = DistanceUnit.Map(static unit => (Notation)new Notation.Number { Suffix = unit }) || across.Notation };

    private static Option<View> Cluster(Seq<View> members) => members.IsEmpty ? None : Some<View>(new Flex(PhysicalAxis.Vertical, members) { Style = new(StyleRole.Hud) });

    private static View Corners(Option<View> start, Option<View> end)
        => new Flex(PhysicalAxis.Horizontal, start.ToSeq() + Seq(new Layers().Stretched(PhysicalAxis.Horizontal)) + end.ToSeq()).Stretched(PhysicalAxis.Horizontal);

    // --- [READS]

    private Seq<(Series<T> Series, Seq<(Key Key, T Entity, View View)> Members)> Layered(Seq<(Series<T> Series, uint Ordinal)> shown, Option<ColorAxis> mapped)
        => shown.Rev().Map(held => (held.Series, held.Series.Entities.Current.ToSeq().Flatten()
            .Choose(entity => Placed(held.Series, held.Ordinal, entity, mapped, Identity(entity), Value.Map(read => read(entity)))))).Strict();

    private Option<(Key Key, T Entity, View View)> Placed(Series<T> series, uint ordinal, T entity, Option<ColorAxis> mapped, Key key, Option<double> value)
        => Marked(key, value).Map(states => (key, entity, Faced(series.Face(entity), ColorAxis.Series(mapped, ordinal, series.Color, value), key, states)));

    private Option<HashSet<StyleState>> Marked(Key key, Option<double> value)
        => (Present: !Hidden.Contains(key) && (Isolated.IsEmpty || Isolated.Contains(key)) && ColorAxis.Shows(Color, value), Ghost: Ghosted && !Hidden.Contains(key)) switch {
            (true, _) => Some<HashSet<StyleState>>([]),
            (false, true) => Some<HashSet<StyleState>>([StyleState.Muted]),
            (false, false) => None,
        };

    private static View Faced(View face, DataSeries data, Key key, HashSet<StyleState> states)
        => face with { Key = key, Style = face.Style with { Role = face.Style.Role | Some(StyleRole.Series), Series = data, States = face.Style.States + states } };

    private Selection Toggled => Shown.Bind(static shown => shown.Value).IfNone(() => new Selection.Many(Series.Filter(static series => series.Visible).Map(static series => series.Key)));

    private bool Visible(Series<T> series) => series.Visible && (series.Legend.IsNone || Toggled.Holds(series.Key));

    private Seq<(Series<T> Series, uint Ordinal)> Ordinals(Seq<uint> before)
        => Series.Zip(before, static (series, prior) => (Series: series, Prior: prior))
            .Map((held, index) => (held.Series, Ordinal: held.Series.Legend.IsSome ? held.Prior : before.Last.IfNone(0u) + (uint)index));
}
