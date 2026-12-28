using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Controls.Sequences;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Series<T>(Key Key, string Name, Content<Seq<T>> Entities, Func<T, View> Face) where T : notnull {
    public bool Visible { get; init; } = true;
    public Fraction Opacity { get; init; } = Fraction.MaxValue;
    public Option<Figure> Legend { get; init; }
    public Option<ColorValue> Color { get; init; }
    public Option<Func<T, SKRect>> Bounds { get; init; }
    public Option<Func<T, Vector2>> At { get; init; }
    public Option<Func<Seq<T>, Figure>> Summary { get; init; }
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
        public ImageRegistration Registration { get; init; } = ImageRegistration.Whole;
    }
}

public sealed record SeriesViewer<T>(Part.Navigate Navigation, Seq<Series<T>> Series, Func<T, Key> Identity) : View.Component where T : notnull {
    private readonly record struct Descriptor(T Entity, Option<Vector2> At, Option<SKRect> Bounds);

    private readonly record struct Projected(SequenceEntry<Descriptor> Entry, Option<double> Value, HashSet<StyleState> States);

    private sealed record Layer(Series<T> Source, Seq<(Key Key, T Entity, Option<Vector2> At, View View)> Members, Seq<Pinned> Overview) {
        internal ElementStyle Style => ElementStyle.None with { Opacity = Source.Opacity, States = Source.Entities.States };
    }

    private static readonly StyleSheet s_points = new(HashMap((StyleRole.Series, ViewStyle.Empty with { Strokes = Seq(new Stroke(new ColorValue.Data())) })));

    public ViewerTool Tool { get; init; } = new ViewerTool.Select();
    public Option<SequenceDomain> Domain { get; init; }
    public Option<Bound<float>> Playhead { get; init; }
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
    public Seq<Guide> AdditionalGuides { get; init; }
    public Seq<View> Controls { get; init; }
    public bool Minimap { get; init; }
    public bool Ruler { get; init; }
    public float Overscan { get; init; } = 0.25f;
    public Option<Factor> Fine { get; init; }
    public Func<Vector2, Vector2, float> Distance { get; init; } = Vector2.Distance;
    public Option<string> DistanceUnit { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context)
        => (Navigation.Plane.Value || Navigation.Plane.Default).Map(view => Viewed(context, view)).IfNone(new Layers { Style = StyleRole.Well });

    private View Viewed(Context context, PlotPlane view) {
        PlotPlane rest = Navigation.Plane.Default.IfNone(view);
        Part.Navigate navigation = Navigation with { Plane = Navigation.Plane with { Value = Some(view), Default = Some(rest) } };
        Option<ColorAxis> filter = Color.Map(axis => axis with { Filter = Window || axis.Filter });
        Option<(Axis Axis, AxisRange Range)> colorWindow = filter.Bind(static color => color.Window.Map(range => (color.Axis, range)));
        Option<ColorAxis> mapped = filter.Map(axis => axis.Filter.Bind(static bound => bound.Value).Bind(axis.Axis.WithDomain)
            .Map(windowed => axis with { Axis = windowed }).IfNone(axis));
        Selection toggled = Shown.Bind(static shown => shown.Value).IfNone(() => new Selection.Many(Series.Filter(static layer => layer.Visible).Map(static layer => layer.Key)));
        HashSet<Key> selected = toHashSet(Selection.Of(Chosen).Ordered);
        Seq<uint> ordinals = Series.Scan(0u, static (count, layer) => layer.Legend.IsSome ? count + 1u : count).Strict();
        uint unlegended = ordinals.Last.IfNone(0u);
        (Option<PhysicalAxis> along, Option<SKRect> viewport) = Viewport(view);
        Seq<Layer> layers = Series.Zip(ordinals, static (layer, ordinal) => (Layer: layer, Ordinal: ordinal))
            .Map((held, index) => (held.Layer, Ordinal: held.Layer.Legend.IsSome ? held.Ordinal : unlegended + (uint)index))
            .Filter(held => held.Layer.Visible && toggled.Holds(held.Layer.Key)).Rev()
            .Map(held => LayerOf(held.Layer, held.Ordinal, along, viewport, rest, selected, colorWindow, mapped, context)).Strict();
        PlotPlane.Track primary = Primary(view);
        Option<PlotPlane.Track> ruler = Ruler || Tool is ViewerTool.Measure ? Ruled(view, primary) : None;
        Seq<View> needle = SequenceProjection.Needle(Playhead, primary.Along);
        Seq<View> guide = (from playhead in Playhead.Filter(static head => head.Settable)
                           let limits = SequenceProjection.Total(navigation.Bounds.Bind(bounds => bounds.Dimension(primary.Along)).Map(static bound => bound.Domain),
                               Domain, Primary(rest).Axis.Domain)
                           let seek = SequenceProjection.Seek(primary, playhead, Domain.IfNone(SequenceDomain.Continuous.Free), limits, Fine)
                           select (SequenceProjection.Strip(primary, StyleRole.Lane, seek) with { Guides = [new Guide(primary.Along)] })
                               .Stretched(primary.Along)).ToSeq();
        View chart = new Chart([]) {
            Title = context.Format.Culture.TextInfo.Listed(layers.Map(static layer => layer.Source.Name)),
            Plane = view,
            PlotStyle = new(StyleRole.Well),
            Color = mapped,
            ShowLegend = false,
            Guides = Guides.IfNone([]),
            AdditionalGuides = AdditionalGuides,
            Channel = Channel,
            LinkedProbe = LinkedProbe,
            LinkedRange = LinkedRange,
            Interaction = navigation,
            Brush = Tool is ViewerTool.Region region ? new Brush(region.Brush) : None,
            Annotations = Seq(new Pinned(view.Center, Entities(view, layers))) + needle.Map(mark => new Pinned(view.Center, mark)) + Overlay(context, view, ruler).ToSeq(),
            Hovered = Hovered,
            Pointed = Pointed,
            Probe = Tip.Map(tip => Tipped(tip, layers)),
        }.Grown();
        Seq<LegendEntry> swatches = Series.Choose(static layer => layer.Legend.Map(figure => new LegendEntry(layer.Key, layer.Name) { Figure = figure, Color = layer.Color })).Strict();
        Seq<View> legend = filter.Map<View>(static color => new Legend.Ramp(color)).ToSeq() + (swatches.IsEmpty ? [] : Seq<View>(new Legend.Swatches(swatches) {
            Shown = Shown.Map(shown => shown with { Value = toggled }),
        }));
        Seq<View> status = layers.Choose(static layer => layer.Source.Entities switch {
            Content<Seq<T>>.Pending pending => Some<View>(new ProgressIndicator(pending.Work.IfNone(new Progress.Waiting())) { Kind = ControlKind.Gauge }),
            Content<Seq<T>>.Failed failed => Some(failed.Drawn(static _ => Empty)),
            Content<Seq<T>>.Ready or Content<Seq<T>>.Empty => None,
        }) + (layers.ForAll(static layer => layer.Source.Entities is Content<Seq<T>>.Empty)
            ? layers.Map(static layer => layer.Source.Entities).Find(static content => content.Message.IsSome).Map(content => content.Drawn(static _ => Empty)).ToSeq()
            : []);
        Seq<View> gauges = ruler.Filter(_ => Ruler).Map(track => (SequenceProjection.Strip(track, StyleRole.Hud, new Mark(new Figure.Region()) {
            Inspect = false, Style = StyleRole.Track,
        }) with { Guides = [new Guide(track.Along)] }).Stretched(track.Along)).ToSeq();
        Seq<View> saved = Saved.IsEmpty ? [] : [new ChoiceField<PlotPlane>(new Chosen<PlotPlane>.One(Navigation.Plane)) {
            Offered = Saved.Map(static item => item.Plane),
            Face = plane => new Item<PlotPlane>(Saved.Find(item => item.Plane == plane).Map(static item => item.Name)
                .IfNone(() => plane.Spoken(plane.Center, context.Format))),
        }];
        View projected = new Layers(chart, new Flex(PhysicalAxis.Vertical,
            Corners(Controls + saved + status, [navigation.Zooms]),
            Empty.Grown(),
            Corners(Pointer.Map<View>(at => new Text(view.Spoken(at, context.Format)) { Style = StyleRole.Readout }).ToSeq(),
                legend + (Minimap ? Seq(Overview()) : []))).Grown()).Grown();
        return new Flex(primary.Along.Cross, Seq(projected) + guide + gauges).Grown();

        View Overview()
            => navigation.Overview(layers.Filter(static layer => !layer.Overview.IsEmpty).Map(layer => new Plotted(rest, layer.Overview) {
                Key = layer.Source.Key, Style = layer.Style,
            }.Grown())
                + (from bound in LinkedRange
                   from range in bound.Value.Bind(identity)
                   where range.Compatible(rest, Channel)
                   select (View)new Mark(SequenceProjection.Region(range.Channel.Along, range.Range)) { Inspect = false, Style = StyleRole.Selection }).ToSeq()
                + (from bound in LinkedProbe
                   from probe in bound.Value.Bind(identity)
                   where probe.Compatible(rest, Channel)
                   select probe).ToSeq().Bind(probe => rest.Dimensions.Map<View>(dimension =>
                       SequenceProjection.Line(dimension.Along, dimension.Along.Of(probe.Data), StyleRole.Crosshair)))
                + SequenceProjection.Needle(Playhead, Primary(rest).Along)) with {
                Style = new(StyleRole.Well) { Rules = mapped.Map(static color => color.Rules).IfNone(StyleSheet.Empty) },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Image,
                    Label = context.Format.Culture.TextInfo.Listed(AxisRange.Ends.Map(end =>
                        view.Spoken(view.Dimensions.Fold(Vector2.Zero, (at, held) => held.Along.With(at, end.Get(held.Axis.Domain))), context.Format))),
                },
            };
    }

    private View Entities(PlotPlane plane, Seq<Layer> layers) {
        View Stacked(Func<View, Key, View> member)
            => new Plotted(plane, layers.Map(layer => new Pinned(plane.Center, new Plotted(plane,
                layer.Members.Map(held => new Pinned(held.At.IfNone(plane.Center), member(held.View, held.Key)))) {
                Key = layer.Source.Key,
                Style = layer.Style,
                Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = layer.Source.Name },
            }.Grown()))).Grown();
        return Tool is ViewerTool.Select && Chosen.IsSome
            ? new Part.Choose(layers.Bind(static layer => layer.Members).Map(static member => member.Key).Distinct().Strict(), Chosen).Drawn(Stacked)
            : Stacked(static (face, _) => face);
    }

    private Option<Pinned> Overlay(Context context, PlotPlane view, Option<PlotPlane.Track> ruler)
        => Tool switch {
            ViewerTool.Select or ViewerTool.Pan or ViewerTool.Region => None,
            ViewerTool.Measure measure => new Pinned(view.Center, new Part.Drag<Seq<Vector2>>(measure.Points, Grips.Indexed(Lens.identity<Seq<Vector2>>())) { Fine = Fine }
                .Drawn(view, measure.Points.Value.Map(points => {
                    bool closed = measure.Closed && points.Count > 2;
                    Seq<Vector2> vertices = closed && points.Head != points.Last ? points + points.Head.ToSeq() : points;
                    return Seq<View>(new Mark(new Figure.Path(points) { Closed = closed }) { Inspect = false, Style = StyleRole.Crosshair })
                        + vertices.Zip(vertices.Skip(1)).Filter(static ends => ends.First != ends.Second).Choose(ends =>
                            Some(Distance(ends.First, ends.Second)).Filter(float.IsFinite).Map<View>(length =>
                            new Mark(new Figure.Label(new Figure.Path([ends.First, ends.Second]), [
                                ruler.Map(track => track.Axis.Spoken(length, context.Format)).IfNone(() => context.Format.Write(
                                    DistanceUnit.Map(unit => new Notation.Number { Suffix = unit }).IfNone(static () => new Notation.Number()), length)),
                            ])) { Inspect = false, Style = StyleRole.Label }));
                }).IfNone([])).Grown()),
            ViewerTool.Mark mark => Covered(mark, Navigation.Plane.Default.IfNone(view)),
        };

    private static Pinned Covered(ViewerTool.Mark mark, PlotPlane rest) {
        (Vector2 low, Vector2 extent) = rest.Dimensions.Fold((Low: Vector2.Zero, Extent: Vector2.One), static (area, dimension) =>
            (dimension.Along.With(area.Low, dimension.Axis.Domain.Low), dimension.Along.With(area.Extent, float.Abs(dimension.Axis.Domain.Span))));
        return new Pinned(low, mark.Of.Drawn(extent, mark.Rules, mark.Registration)) { Span = extent };
    }

    private static Func<PlotPlane, Nearest, View> Tipped(Func<T, View> tip, Seq<Layer> layers) {
        HashMap<Key, T> entities = layers.Bind(static layer => layer.Members)
            .Fold(HashMap<Key, T>(), static (map, member) => map.AddOrUpdate(member.Key, member.Entity));
        return (view, nearest) => {
            Seq<(Vector2 At, View Card)> cards = toSeq(nearest.Data.Map((key, datum) => entities.Find(key)
                .Map(entity => (At: view.Constrained(datum.Value), Card: (View)new Flex(PhysicalAxis.Vertical, tip(entity)) { Style = StyleRole.Tooltip }))).Values).Somes().Strict();
            return view is PlotPlane.Polar or PlotPlane.Track
                ? cards.Head.Map(first => new Flex(PhysicalAxis.Vertical, cards.Map(static card => card.Card)) { Align = view.ReadoutAlign(first.At) }.Grown()).IfNone(Empty)
                : new Plotted(view, cards.Map(static card => new Pinned(card.At, card.Card) { Align = UnitPoint.Center })).Grown();
        };
    }

    private static View Corners(Seq<View> leading, Seq<View> trailing) {
        static Seq<View> Cluster(Seq<View> views) => views.IsEmpty ? [] : [new Flex(PhysicalAxis.Vertical, views) { Style = StyleRole.Hud }];
        return leading.IsEmpty && trailing.IsEmpty ? Empty : new Flex(PhysicalAxis.Horizontal,
            Cluster(leading) + Seq(Empty.Stretched(PhysicalAxis.Horizontal)) + Cluster(trailing)) { Wraps = true }.Stretched(PhysicalAxis.Horizontal);
    }

    // --- [TRACKS]

    private Option<PlotPlane.Track> Ruled(PlotPlane view, PlotPlane.Track primary) {
        PhysicalAxis along = view is PlotPlane.Polar ? PhysicalAxis.Vertical : primary.Along;
        Vector2 middle = new(0.5f);
        Vector2 start = view is PlotPlane.Polar ? middle : along.With(middle, 0f);
        Vector2 end = view is PlotPlane.Polar ? PhysicalAxis.Horizontal.With(middle, 1f) : along.With(middle, 1f);
        return AxisRange.Validated(0f, Distance(view.Value((SKPoint)start), view.Value((SKPoint)end))).ToOption().Map(range =>
            new PlotPlane.Track(primary.Along, new Axis.Linear(range) {
                Notation = DistanceUnit.Map<Notation>(static unit => new Notation.Number { Suffix = unit })
                    || view.Dimension(along).Bind(static axis => axis.Notation),
            }));
    }

    private PlotPlane.Track Primary(PlotPlane view) {
        PhysicalAxis along = Channel.Map(static channel => channel.Along).Filter(axis => view.Dimension(axis).IsSome).IfNone(PhysicalAxis.Horizontal);
        return view is PlotPlane.Track track ? track : new PlotPlane.Track(along, view.Ruler(along));
    }

    // --- [PROJECTION]

    private (Option<PhysicalAxis> Along, Option<SKRect> Bounds) Viewport(PlotPlane view) {
        static bool Bounded(Axis axis) => axis is not (Axis.Periodic or Axis.Warped) && (axis is not Axis.Aligned aligned || Bounded(aligned.Basis));
        Option<PhysicalAxis> along = view is PlotPlane.Track track ? Some(track.Along) : None;
        Seq<(PhysicalAxis Along, Axis Axis)> dimensions = view.Dimensions.Strict();
        return (along, view is PlotPlane.Cartesian or PlotPlane.Track && dimensions.ForAll(held => Bounded(held.Axis))
            ? Some(dimensions.Fold(SKRect.Empty, (box, held) => {
                (float low, float high) = SequenceProjection.Expanded(held.Axis.Domain, Overscan);
                return along.IsSome || held.Along == PhysicalAxis.Horizontal
                    ? new SKRect(low, box.Top, high, box.Bottom)
                    : new SKRect(box.Left, low, box.Right, high);
            }))
            : None);
    }

    private Layer LayerOf(Series<T> series, uint ordinal, Option<PhysicalAxis> along, Option<SKRect> viewport, PlotPlane rest,
        HashSet<Key> selected, Option<(Axis Axis, AxisRange Range)> filter, Option<ColorAxis> mapped, Context context) {
        SequenceIndex<Descriptor> index = SequenceIndex<Descriptor>.Cached(series, (Identity, along), () => new SequenceIndex<Descriptor>(
            series.Entities.Current.ToSeq().Flatten().Map(entity => {
                Option<SKRect> bounds = series.Bounds.Map(read => read(entity).Standardized).Filter(SpatialIndex.Finite);
                Option<Vector2> at = series.At.Map(read => read(entity)).Filter(Figure.Placeable);
                return new Descriptor(entity, at || bounds.Map(static box => new Vector2(box.MidX, box.MidY)),
                    bounds || at.Map(static point => new SKRect(point.X, point.Y, point.X, point.Y)));
            }), item => Identity(item.Entity), held => held.Bounds.Map(box => along.Map(axis => axis.Map(
                horizontal: new SKRect(box.Left, 0f, box.Right, 0f), vertical: new SKRect(box.Top, 0f, box.Bottom, 0f))).IfNone(box))));
        Seq<SequenceEntry<Descriptor>> visible = index.Query(viewport, selected);
        bool summarize = Minimap && (series.Summary.IsSome || series.At.IsSome || series.Bounds.IsSome);
        HashSet<int> orders = summarize ? toHashSet(visible.Map(static entry => entry.Order)) : [];
        Seq<Projected> projected = (summarize ? index.Entries : visible).Filter(entry => !Hidden.Contains(entry.Key)).Choose(entry => {
            Option<double> value = Value.Map(read => read(entry.Item.Entity)).Filter(double.IsFinite);
            return States(entry.Key, value).Map(states => new Projected(entry, value, states));
        }).Strict();

        Option<HashSet<StyleState>> States(Key key, Option<double> value) {
            bool shown = (Isolated.IsEmpty || Isolated.Contains(key)) && filter.ForAll(window => value.ForAll(held => window.Axis.Contains(window.Range, (float)held)));
            HashSet<StyleState> states = shown ? [] : [StyleState.Muted];
            return shown || Ghosted ? Some(selected.Contains(key) ? states.TryAdd(StyleState.Chosen) : states) : None;
        }

        DataSeries Data(Option<double> value)
            => new DataSeries(ordinal) { Color = series.Color, Value = value } switch { var data => mapped.Map(color => color.Placed(data)).IfNone(data) };

        Mark Marked(Figure figure, HashSet<StyleState> states, Option<double> value = default)
            => new(figure) {
                Inspect = false,
                Style = new(StyleRole.Series) {
                    Series = Data(value), States = states,
                    Rules = figure is Figure.Points ? s_points : StyleSheet.Empty,
                },
            };

        Seq<(Key Key, T Entity, Option<Vector2> At, View View)> members = projected.Filter(row => !summarize || orders.Contains(row.Entry.Order)).Map(row => {
            SequenceEntry<Descriptor> entry = row.Entry;
            View face = series.Face(entry.Item.Entity);
            return (entry.Key, entry.Item.Entity, entry.Item.At, View: face with {
                Key = entry.Key,
                Style = face.Style with {
                    Role = face.Style.Role | Some(StyleRole.Series),
                    States = face.Style.States + row.States,
                    Series = Data(row.Value),
                },
            });
        }).Strict();
        Seq<Pinned> overview = (Minimap, summarize) switch {
            (false, _) => [],
            (_, true) => series.Summary.Map(summarizer => projected.IsEmpty ? [] : Seq<View>(Marked(summarizer(projected.Map(static held => held.Entry.Item.Entity)), [])))
                .IfNone(() => Summarized(rest, projected, Marked, mapped.Filter(_ => series.Color.IsNone), context)).Map(mark => new Pinned(rest.Center, mark)),
            _ => members.Choose(member => member.View is Mark mark
                ? Some(new Pinned(member.At.IfNone(rest.Center), new Mark(mark.Figure) { Inspect = false, Style = mark.Style }))
                : None) is var marks && !marks.IsEmpty
                    ? marks
                    : projected.IsEmpty ? [] : series.Legend.Map(figure => new Pinned(rest.Center, Marked(figure, []))).ToSeq(),
        };
        return new Layer(series, members, overview.Strict());
    }

    private static Seq<View> Summarized(PlotPlane plane, Seq<Projected> entries, Func<Figure, HashSet<StyleState>, Option<double>, Mark> marked,
        Option<ColorAxis> colors, Context context) {
        int capacity = float.IsFinite(context.Width) ? int.Max(1, int.CreateSaturating(context.Width / context.Theme.Control)) : 1;
        return toSeq(entries.GroupBy(static row => row.States).OrderBy(static rows => rows.Key.Contains(StyleState.Chosen)))
            .Bind(group => {
                Seq<Projected> rows = toSeq(group).Strict();
                (Seq<Projected> regions, Seq<Projected> points) = rows.Partition(static row => row.Entry.Item.Bounds.Exists(static box => box.Width > 0f || box.Height > 0f));
                bool detail = group.Key.Contains(StyleState.Chosen) || regions.Count <= capacity;
                Seq<View> areas = detail
                    ? regions.Choose(row => row.Entry.Item.Bounds.Bind(box => Outline(box, plane)).Map<View>(figure => marked(figure, group.Key, row.Value)))
                    : regions.Choose(static row => row.Entry.Item.Bounds).Fold(Option<SKRect>.None, static (prior, next) => Some(prior.Map(left => new SKRect(
                        float.Min(left.Left, next.Left), float.Min(left.Top, next.Top), float.Max(left.Right, next.Right), float.Max(left.Bottom, next.Bottom))).IfNone(next)))
                        .Bind(box => Outline(box, plane)).Map<View>(figure => marked(figure, group.Key.TryAdd(StyleState.Muted), None)).ToSeq();
                return areas + toSeq((detail ? points : rows).Choose(row => row.Entry.Item.At.Map(at => (At: at, Color: Swatch(row.Value))))
                    .GroupBy(static row => row.Color).Select(bucket => (View)marked(new Figure.Points(toSeq(bucket.Select(static point => point.At))), group.Key, bucket.Key)));
            }).Strict();

        Option<double> Swatch(Option<double> value)
            => from axis in colors
               from sample in value
               let fraction = axis.Axis.Fraction((float)sample)
               where float.IsFinite(fraction)
               let nearest = float.Round(float.Clamp(fraction, 0f, 1f) * capacity, MidpointRounding.ToEven) / capacity
               select (double)axis.Axis.Value(nearest);

        static Option<Figure> Outline(SKRect box, PlotPlane plane)
            => plane is PlotPlane.Track track
                ? AxisRange.Validated(track.Along.Map(horizontal: box.Left, vertical: box.Top), track.Along.Map(horizontal: box.Right, vertical: box.Bottom)).ToOption()
                    .Map<Figure>(span => SequenceProjection.Region(track.Along, span))
                : Figure.Region.Spanning(box).Map<Figure>(static region => region)
                    || Some<Figure>(new Figure.Path([new Vector2(box.Left, box.Top), new Vector2(box.Right, box.Bottom)]));
    }
}
