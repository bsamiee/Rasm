using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ChartDrawing {
    private sealed record Layer(Series Series, uint Ordinal, bool Shown, PlotPlane Plane, Fin<Option<Marks>> Placed) {
        internal Option<Marks> Marks => Placed.ToOption().Bind(static held => held);

        internal Option<Figure> Traced => Marks.Bind(static marks => marks is Figure figure ? Some(figure) : None);

        internal Seq<Observation> Observations => Marks.Bind(static marks => marks is Seq<Observation> held ? Some(held) : None).IfNone([]);

        internal Seq<Key> Keys => Traced.IsSome ? [Series.Key] : Observations.Map(static held => held.Key);

        internal Figure Spoken => Traced.IfNone(() => new Figure.Points(Observations.Choose(static held => held.Center).Strict()));
    }

    private readonly record struct Reading(Layer Layer, Option<Observation> Of, DataPoint Datum) {
        internal string Name => Of.Map(static held => held.Name.IfNone(held.Key.Identifier)).IfNone(Layer.Series.Name);
    }

    private static readonly Messages s_messages = Messages.Of(typeof(Chart).Assembly);
    private static readonly StyleSheet s_points = new(HashMap((StyleRole.Series, ViewStyle.Empty with { Strokes = Seq(new Stroke(new ColorValue.Data())) })));

    private readonly Chart _chart;
    private readonly QuantityFormat _format;
    private readonly string _title;
    private readonly PlotPlane _rest;
    private readonly PlotPlane _plane;
    private readonly PlotPlane.Track _primary;
    private readonly Option<Interaction.Navigate> _navigation;
    private readonly Option<ColorAxis> _color;
    private readonly Selection _visible;
    private readonly HashSet<Key> _chosen;
    private readonly Seq<Layer> _layers;

    internal ChartDrawing(Chart chart, QuantityFormat format, PlotPlane fitted, Seq<Series> arranged, SKSize room) {
        Option<Interaction.Navigate> navigation = chart.Tools.Choose(static tool => tool is Interaction.Navigate held ? Some(held) : None).Head;
        (_chart, _format, _title, _visible) = (chart, format, chart.Caption(format), chart.Visible);
        _rest = navigation.Bind(static held => held.Plane.Default).IfNone(fitted);
        _plane = navigation.Bind(static held => held.Plane.Value).IfNone(_rest);
        _primary = Primary(_plane);
        _navigation = navigation.Map(held => held with { Plane = held.Plane with { Value = Some(_plane), Default = Some(_rest) } });
        _color = chart.Color.Map(color => chart.RescalesColor
            ? color.Window.Bind(color.Axis.WithDomain).Map(axis => color with { Axis = axis }).IfNone(color) : color);
        _chosen = toHashSet(Selection.Of(chart.Chosen).Ordered);
        HashMap<Key, uint> ordinals = toHashMap(toSeq(arranged.OrderBy(held => !Listed(held))).Map(static (held, index) => (held.Key, Index: (uint)index)).DistinctBy(static held => held.Key));
        _layers = arranged.Map(held => {
            PlotPlane plane = held.Plane.IfNone(_plane);
            return new Layer(held, ordinals[held.Key], chart.Shows(held, _visible), plane, held.In(Framed(plane, room)));
        }).Strict();
    }

    private bool Listed(Series series) => series.Legend.IsSome || _chart.Color.IsNone || series.Color.IsSome || series.Value.IsNone;

    private PlotPlane.Track Primary(PlotPlane view) {
        PhysicalAxis along = _chart.Channel.Map(static channel => channel.Along).Filter(axis => view.Dimension(axis).IsSome).IfNone(PhysicalAxis.Horizontal);
        return view is PlotPlane.Track track ? track : new PlotPlane.Track(along, view.Ruler(along));
    }

    private static PlotFrame Framed(PlotPlane plane, SKSize room) {
        float width = float.IsFinite(room.Width) ? float.Max(1f, room.Width) : 1f;
        float height = float.IsFinite(room.Height) ? float.Max(1f, room.Height) : width / plane.Aspect.Map(static ratio => (float)ratio).IfNone(1f);
        return plane.In(SKRect.Create(width, height));
    }

    private Pinned Over(View view) => new(_plane.Center, view);

    // --- [PLOT]

    internal View Drawn(Context context) {
        Option<LinkedCursor> cursor = Cursor;
        Seq<Guide> guides = _chart.Guides.IfNone(() => _layers.IsEmpty || _layers.Exists(static layer => layer.Series.Measured)
            ? _plane.Dimensions.Map(static held => new Guide(held.Along)) : []);
        Option<PlotPlane.Track> ruler = Ruled;
        Seq<Pinned> interior = _chart.Backgrounds
            + Seq(Over(Stacked()))
            + _layers.Filter(static layer => layer.Shown).Choose(layer => layer.Series.LabelAt.Map(at => Over(new View.Plotted(layer.Plane,
                new Pinned(at, new View.Text(layer.Series.Name) { Role = TypeRole.Label }) { Align = UnitPoint.Center }).Grown())))
            + _chart.Annotations
            + Scrubber.Needle(_chart.Playhead, _primary.Along).Map(Over)
            + _chart.Tools.Bind(tool => tool switch {
                Brush brush => [Over(brush.Drawn(_plane))],
                Measurement measurement => [Over(Measured(measurement, ruler))],
                ImageMark mark => [Covered(mark)],
                null or Interaction or Scrub => Seq<Pinned>(),
            })
            + (from bound in _chart.Range
               from range in bound.Value.Bind(identity)
               where range.Compatible(_plane, _chart.Channel)
               select Over(range.Drawn(_plane, bound))).ToSeq()
            + cursor.Map(held => Over(Read(Near(held), linked: true))).ToSeq();
        Seq<Interaction.Drag> drags = _chart.Tools.Choose(static tool => tool switch {
            Interaction.Drag drag => Some(drag),
            Scrub scrub => Some(scrub.Drag),
            null or Interaction or Brush or Measurement or ImageMark => None,
        }).Strict();
        Option<Interaction> pressed = _chart.Tools.Choose(static tool => tool is Interaction held and not (Interaction.Navigate or Interaction.Drag) ? Some(held) : None).Head;
        View plot = new View.Plotted(_plane, drags.IsEmpty ? interior
            : Seq(Over(drags.Fold(new View.Plotted(_plane, interior).Grown(), (held, drag) => drag.Drawn(_plane, held).Grown())))) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Style = _chart.PlotStyle with { Rules = Rules.Combine(_chart.PlotStyle.Rules) },
            Behavior = Behavior.None with { Interaction = drags.IsEmpty ? pressed || _navigation.Map<Interaction>(static held => held) : None },
            Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = _title, Chart = Described(guides, cursor) },
            Guides = guides,
            Hovered = _chart.Hovered,
            Pointed = Pointed,
            Crosshair = Some<Func<Nearest, View>>(nearest => Read(nearest, linked: false)),
        };
        Seq<View> strips = _chart.Playhead.Filter(static head => head.Settable).Map(head => new Scrubber(_primary, head) {
            Domain = _chart.Sequence,
            Bounds = _navigation.Bind(static held => held.Bounds).Bind(bounds => bounds.Dimension(_primary.Along)).Map(static bound => bound.Domain)
                || _chart.Sequence.Bind(static held => held.DisplayRange) || Some(Primary(_rest).Axis.Domain),
            Fine = _chart.Fine,
        }.Stretched(_primary.Along)).ToSeq()
            + ruler.Filter(_ => _chart.Ruler).Map(track => new View.Plotted(track, new Pinned(track.Center, new View.Mark(new Figure.Region()) { Inspect = false, Style = StyleRole.Track })) {
                Style = StyleRole.Hud, Guides = [new Guide(track.Along)],
            }.Stretched(track.Along)).ToSeq();
        Seq<View> panels = Panels(context, cursor);
        View charted = panels.IsEmpty ? plot : new View.Layers(plot.Cons(panels));
        return strips.IsEmpty ? charted : new View.Flex(_primary.Along.Cross, charted.Grown().Cons(strips)).Grown();
    }

    private StyleSheet Rules => _color.Map(static color => color.Rules).IfNone(StyleSheet.Empty);

    // --- [LAYERS]

    private View Stacked() {
        Seq<Layer> drawn = _layers.Filter(layer => !_chart.Hidden.Contains(layer.Series.Key) && (layer.Shown || _chart.WhenHidden.DrawsMuted)).Strict();
        return _chart.Chosen.Filter(static chosen => chosen.Settable).Match(
            Some: chosen => new Interaction.Choose(drawn.Filter(static layer => layer.Shown).Bind(static layer => layer.Keys).Distinct().Strict(), chosen).Drawn(Members),
            None: () => Members(static (view, _) => view));

        View Members(Func<View, Key, View> member)
            => new View.Plotted(_plane, drawn.Map(layer => Over(layer.Series.Computed
                ? new View.Adaptive(room => layer.Series.In(Framed(layer.Plane, new SKSize(room.Width, room.Height))).ToOption().Bind(static placed => placed)
                    .Map(marks => Layered(layer, marks, member)).IfNone(View.Empty)).Grown()
                : layer.Marks.Map(marks => Layered(layer, marks, member)).IfNone(View.Empty)))).Grown();
    }

    private View Layered(Layer layer, Marks marks, Func<View, Key, View> member) {
        Series series = layer.Series;
        Seq<Pinned> pins = marks switch {
            null => [],
            Figure figure => [new Pinned(layer.Plane.Center, member(Traced(layer, figure), series.Key))],
            Seq<Observation> observations => Placed(observations),
        };
        return new View.Plotted(layer.Plane, pins) {
            Key = marks is Seq<Observation> ? Some(series.Key) : None,
            Style = ElementStyle.None with { Opacity = series.Opacity, States = series.Layout.States },
            Spoken = marks is Seq<Observation> ? Accessible.Derived with { Role = AccessRole.Group, Label = series.Name } : Accessible.Derived,
        }.Grown();

        Seq<Pinned> Placed(Seq<Observation> observations) {
            Seq<(Observation Of, HashSet<StyleState> States)> seen = Seen(layer, observations).Choose(held => States(layer, held).Map(states => (held, states))).Strict();
            return seen.Map(held => new Pinned(held.Of.Center.IfNone(layer.Plane.Center), member(Faced(layer, held.Of, held.States), held.Of.Key)))
                + series.Labels.Map(label => seen.Choose(held => held.Of.Center.Map(at => new Pinned(at, label(held.Of)) { Align = UnitPoint.Center }))).IfNone([]);
        }
    }

    private Seq<Observation> Seen(Layer layer, Seq<Observation> observations) {
        Option<PhysicalAxis> along = layer.Plane is PlotPlane.Track track ? Some(track.Along) : None;
        return layer.Series.Computed ? observations : KeyedIndex<Observation>.Cached(layer.Series, along, () => new KeyedIndex<Observation>(observations, static held => held.Key, held => held.Extent.Map(box => along.Map(axis => axis.Map(
            horizontal: new SKRect(box.Left, 0f, box.Right, 0f), vertical: new SKRect(box.Top, 0f, box.Bottom, 0f))).IfNone(box))))
            .Query(Window(layer.Plane, along), _chosen).Map(static entry => entry.Item);
    }

    private Option<SKRect> Window(PlotPlane plane, Option<PhysicalAxis> along) {
        Seq<(PhysicalAxis Along, Axis Axis)> dimensions = plane.Dimensions.Strict();
        return plane is PlotPlane.Cartesian or PlotPlane.Track && dimensions.ForAll(static held => Bounded(held.Axis))
            ? Some(dimensions.Fold(SKRect.Empty, (box, held) => {
                (float low, float high) = held.Axis.Domain.Widened(_chart.Overscan);
                return along.IsSome || held.Along == PhysicalAxis.Horizontal
                    ? new SKRect(low, box.Top, high, box.Bottom)
                    : new SKRect(box.Left, low, box.Right, high);
            }))
            : None;

        static bool Bounded(Axis axis) => axis is not (Axis.Periodic or Axis.Warped) && (axis is not Axis.Aligned aligned || Bounded(aligned.Basis));
    }

    private Option<HashSet<StyleState>> States(Layer layer, Observation held) {
        bool shown = layer.Shown && _chart.Isolates(held.Key, layer.Series.Key) && _chart.Colors(held.Value);
        return _chart.Hidden.Contains(held.Key) || !(shown || _chart.WhenHidden.DrawsMuted) ? None : Some(Stated(shown, held.Key));
    }

    private HashSet<StyleState> Stated(bool shown, Key key) {
        HashSet<StyleState> states = shown ? [] : [StyleState.Muted];
        return _chosen.Contains(key) ? states.TryAdd(StyleState.Chosen) : states;
    }

    private DataSeries Data(Layer layer, Option<double> value) {
        DataSeries data = new(layer.Ordinal) { Color = layer.Series.Color, Value = value };
        return _color.Map(color => color.Placed(data)).IfNone(data);
    }

    private View.Mark Traced(Layer layer, Figure figure)
        => new(figure) {
            Key = layer.Series.Key,
            Inspect = layer.Shown,
            Spoken = Accessible.Derived with { Label = layer.Series.Name },
            Style = new(layer.Series.Role | Some(StyleRole.Series)) { Series = Data(layer, layer.Series.Value), States = Stated(layer.Shown, layer.Series.Key) },
        };

    private View Faced(Layer layer, Observation held, HashSet<StyleState> states) {
        View face = held.Face();
        return face with {
            Key = held.Key,
            Spoken = face.Spoken with { Label = face.Spoken.Label || held.Name },
            Style = (face.Style with {
                Role = face.Style.Role | layer.Series.Role | Some(StyleRole.Series),
                States = face.Style.States + states,
                Series = Data(layer, held.Value || layer.Series.Value),
            }).Combine(layer.Series.Styled(held)),
        };
    }

    // --- [CURSOR]

    private Option<LinkedCursor> Cursor
        => _chart.Cursor.Bind(static bound => bound.Value).Bind(identity)
                .Bind(held => Resolved(held) || Some(held).Filter(cursor => cursor.Compatible(_plane, _chart.Channel)))
            || _chart.Tools.Choose(static tool => tool is Scrub scrub ? scrub.At.Value : None).Head.Filter(Figure.Placeable)
                .Map(at => new LinkedCursor(_plane.Constrained(at)) { Channel = _chart.Channel });

    private Option<LinkedCursor> Resolved(LinkedCursor cursor)
        => from point in cursor.Point
           from key in point.Key
           from layer in _layers.Find(held => held.Series.Key == point.Series)
           where cursor.Channel.Match(Some: channel => channel.Compatible(_plane, _chart.Channel), None: () => _chart.Channel.IsNone)
           from index in (layer.Traced.IsSome ? layer.Series.Keys : layer.Keys.Strict()).Position(key)
           from datum in layer.Traced.Match(
               Some: figure => figure.Data.Find(held => held.Index == index),
               None: () => layer.Observations[index].Center.Map(at => new DataPoint(index, at)))
           select new LinkedCursor(Positioned(layer, datum.Value, None)) { Channel = _chart.Channel || layer.Series.Channel, Point = point with { Point = datum } };

    private Nearest Near(LinkedCursor cursor)
        => new([], toHashMap(cursor.Point.Map(point => (
            point.Key.Filter(_ => _layers.Exists(layer => layer.Series.Key == point.Series && layer.Traced.IsNone)).IfNone(point.Series), point.Point)).ToSeq())) {
            Position = cursor.At,
            Channel = cursor.Channel,
        };

    private Option<Func<Option<Nearest>, IO<Unit>>> Pointed
        => _chart.Cursor.Filter(static bound => bound.Settable)
            .Map<Func<Option<Nearest>, IO<Unit>>>(bound => nearest => _chart.Pointed.Map(report => report(nearest)).IfNone(unitIO)
                .Bind(_ => bound.Write(EditPhase.Preview, nearest.Bind(near => Linked(near)))))
            || _chart.Pointed;

    private Option<LinkedCursor> Linked(Nearest nearest) {
        Option<Reading> read = Readings(nearest).Head;
        return (read.Map(held => Positioned(held.Layer, held.Datum.Value, nearest.Position)) || nearest.Position).Map(at => new LinkedCursor(at) {
            Channel = _chart.Channel || read.Bind(static held => held.Layer.Series.Channel) || nearest.Channel,
            Point = read.Map(static held => new SeriesPoint(held.Layer.Series.Key, held.Datum) {
                Key = held.Of.Map(static observation => observation.Key) || held.Layer.Series.Keys.At(held.Datum.Index),
            }),
        });
    }

    private Seq<Reading> Readings(Nearest nearest)
        => _layers.Filter(static layer => layer.Shown).Bind(layer => layer.Traced.IsSome
            ? nearest.Data.Find(layer.Series.Key).Map(datum => new Reading(layer, None, datum)).ToSeq()
            : layer.Observations.Choose(held => nearest.Data.Find(held.Key).Map(datum => new Reading(layer, held, datum)))).Strict();

    private Vector2 Positioned(Layer layer, Vector2 at, Option<Vector2> pointer)
        => layer.Series.Plane.Fold(at, (_, alternate) => pointer.Filter(_ => alternate.Aspect != _plane.Aspect)
            .IfNone(() => _plane.Value(alternate.ProjectedUnit(at))));

    private View Read(Nearest nearest, bool linked) {
        return _chart.Readout.Map(render => render(_plane, nearest)).IfNone(() => {
            Seq<Reading> read = Readings(nearest);
            Seq<(Vector2 At, View Card)> tips = read.Choose(held => held.Of.Bind(static observation => observation.Tip).Map(tip => (
                _plane.Constrained(Positioned(held.Layer, held.Datum.Value, nearest.Position)),
                (View)new View.Flex(PhysicalAxis.Vertical, tip()) { Style = StyleRole.Tooltip }))).Strict();
            return (tips, read, nearest.Position) switch {
                ([var first, ..], _, _) => _plane is PlotPlane.Polar or PlotPlane.Track
                    ? new View.Flex(PhysicalAxis.Vertical, tips.Map(static tip => tip.Card)) { Align = _plane.ReadoutAlign(first.At) }.Grown()
                    : new View.Plotted(_plane, tips.Map(static tip => new Pinned(tip.At, tip.Card) { Align = UnitPoint.Center })).Grown(),
                (_, [var first, ..], _) => Crosshair(linked ? nearest.Position.IfNone(first.Datum.Value) : Positioned(first.Layer, first.Datum.Value, nearest.Position),
                    read.Map(held => (held.Name, Valued(held)))),
                (_, _, { IsSome: true } position) when linked => position.Map(at => Crosshair(at, [(_title, _plane.Spoken(at, _format))])).IfNone(View.Empty),
                _ => View.Empty,
            };
        });

        string Valued(Reading held)
            => (held.Layer.Traced.Map(figure => figure.Spoken(held.Layer.Plane, held.Datum, _format))
                || held.Of.Bind(static observation => observation.Value).Map(Written)).IfNone(() => held.Layer.Plane.Spoken(held.Datum.Value, _format));
    }

    private string Written(double value) => _color.Map(color => color.Axis.Spoken((float)value, _format)).IfNone(() => _format.Write(new Notation.Number(), value));

    private View Crosshair(Vector2 raw, Seq<(string Name, string Value)> rows) {
        Vector2 at = _plane.Constrained(raw);
        Seq<Pinned> lines = from dimension in _plane.Dimensions
                            where _plane is PlotPlane.Track or PlotPlane.Polar || dimension.Along == PhysicalAxis.Horizontal
                            select Over(Line(dimension.Along, dimension.Along.Of(at)));
        View readout = new View.Flex(PhysicalAxis.Vertical, rows.Map(static row => (View)new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(row.Name) { Role = TypeRole.Label },
            new View.Text(row.Value) { Role = TypeRole.Value }) { Baseline = Baseline.Cap })) {
            Style = StyleRole.Readout,
        };
        return new View.Layers(
            new View.Plotted(_plane, lines).Grown(),
            new View.Flex(PhysicalAxis.Vertical, readout) { Align = _plane.ReadoutAlign(at) }.Grown()).Grown();
    }

    private static View.Mark Line(PhysicalAxis along, float at) => new(Figure.Grid.At(along, at)) { Inspect = false, Style = StyleRole.Crosshair };

    // --- [MEASURING]

    private Option<PlotPlane.Track> Ruled {
        get {
            PhysicalAxis along = _plane is PlotPlane.Polar ? PhysicalAxis.Vertical : _primary.Along;
            Vector2 middle = new(0.5f);
            Vector2 start = _plane is PlotPlane.Polar ? middle : along.With(middle, 0f);
            Vector2 end = _plane is PlotPlane.Polar ? PhysicalAxis.Horizontal.With(middle, 1f) : along.With(middle, 1f);
            return AxisRange.Validated(0f, _chart.Distance(_plane.Value((SKPoint)start), _plane.Value((SKPoint)end))).ToOption().Map(range =>
                new PlotPlane.Track(_primary.Along, new Axis.Linear(range) {
                    Notation = _chart.DistanceNotation || _plane.Dimension(along).Bind(static axis => axis.Notation),
                }));
        }
    }

    private View Measured(Measurement measurement, Option<PlotPlane.Track> ruler)
        => new Interaction.Drag<Seq<Vector2>>(measurement.Points, Grips.Indexed(Lens.identity<Seq<Vector2>>())) { Fine = _chart.Fine }
            .Drawn(_plane, measurement.Points.Value.Map(points => {
                bool closed = measurement.Closed && points.Count > 2;
                Seq<Vector2> vertices = closed && points.Head != points.Last ? points + points.Head.ToSeq() : points;
                return Seq<View>(new View.Mark(new Figure.Path(points) { Closed = closed }) { Inspect = false, Style = StyleRole.Crosshair })
                    + vertices.Zip(vertices.Skip(1)).Filter(static ends => ends.First != ends.Second).Choose(ends =>
                        Some(_chart.Distance(ends.First, ends.Second)).Filter(float.IsFinite).Map<View>(length =>
                            new View.Mark(new Figure.Label(new Figure.Path([ends.First, ends.Second]), [
                                ruler.Map(track => track.Axis.Spoken(length, _format))
                                    .IfNone(() => _format.Write(_chart.DistanceNotation.IfNone(static () => new Notation.Number()), length)),
                            ])) { Inspect = false, Style = StyleRole.Label }));
            }).IfNone([])).Grown();

    private Pinned Covered(ImageMark mark) {
        (Vector2 low, Vector2 extent) = _rest.Dimensions.Fold((Low: Vector2.Zero, Extent: Vector2.One), static (area, dimension) =>
            (dimension.Along.With(area.Low, dimension.Axis.Domain.Low), dimension.Along.With(area.Extent, float.Abs(dimension.Axis.Domain.Span))));
        return new Pinned(low, mark.Drawn(extent)) { Span = extent };
    }

    // --- [PANELS]

    private Seq<View> Panels(Context context, Option<LinkedCursor> cursor) {
        Seq<(UnitPoint At, View View)> held = (from at in _chart.Zooms from navigation in _navigation select (at, navigation.Zooms)).ToSeq()
            + _chart.Controls
            + Saved.Map(static view => (UnitPoint.Start, view)).ToSeq()
            + Progress.Map(static view => (UnitPoint.Start, view))
            + _chart.Pointer.Map(at => (UnitPoint.BottomLeading, (View)new View.Text(_plane.Spoken(at, _format)) { Style = StyleRole.Readout })).ToSeq()
            + (from at in _chart.Minimap from navigation in _navigation select (at, Overview(context, navigation, cursor))).ToSeq();
        Seq<(UnitPoint At, View View)> legend = _chart.Legend.Map(at => Legends.Map(view => (at, view))).IfNone([]);
        return toSeq((legend + held).GroupBy(static panel => panel.At)).Map(anchored => {
            Seq<View> views = held.Filter(panel => panel.At == anchored.Key).Map(static panel => panel.View).Strict();
            return new View.Flex(PhysicalAxis.Vertical, legend.Filter(panel => panel.At == anchored.Key).Map(static panel => panel.View)
                + (views.IsEmpty ? [] : Seq<View>(new View.Flex(PhysicalAxis.Vertical, views) { Style = StyleRole.Hud }))) { Align = anchored.Key }.Grown();
        }).Strict();
    }

    private Seq<View> Legends {
        get {
            Seq<LegendEntry> entries = toSeq(_layers.Filter(layer => Listed(layer.Series)).OrderBy(static layer => layer.Ordinal)).Map(layer => new LegendEntry(layer.Series.Key, layer.Series.Name) {
                Figure = (layer.Series.Legend || layer.Traced).IfNone(static () => new Figure.Region()),
                Role = layer.Series.Role,
                Color = layer.Series.Color,
                Value = _color.IsNone ? layer.Series.Value : None,
            }).Strict();
            return _chart.Color.Map<View>(static color => new Legend.Ramp(color)).ToSeq()
                + (entries.Count > 1 || (_chart.Shown.IsSome && !entries.IsEmpty)
                    ? Seq<View>(new Legend.Swatches(entries) {
                        Shown = _chart.Shown.IfNone(() => Bound.ReadOnly(new Key.Named(nameof(Chart.Shown)), _title, _visible)) with { Value = _visible },
                    })
                    : []);
        }
    }

    private Option<View> Saved
        => _navigation.Filter(_ => !_chart.Saved.IsEmpty).Map<View>(navigation => new ChoiceField<PlotPlane>(new Chosen<PlotPlane>.One(navigation.Plane)) {
            Offered = _chart.Saved.Map(static saved => saved.Plane),
            Face = plane => new Item<PlotPlane>(_chart.Saved.Find(saved => saved.Plane == plane).Map(static saved => saved.Name).IfNone(() => plane.Spoken(plane.Center, _format))),
        });

    private Seq<View> Progress
        => _layers.Choose(static layer => layer.Placed.Match(
                Succ: _ => layer.Series.Layout is Content<SeriesLayout>.Pending pending ? Some<View>(new ProgressIndicator(pending.Work.IfNone(new Progress.Waiting()))) : None,
                Fail: static error => Some(Chart.Refused(error))))
            + (_layers.ForAll(static layer => layer.Series.Layout is Content<SeriesLayout>.Empty)
                ? _layers.Choose(static layer => layer.Series.Layout.Message).Head.Map<View>(static text => new View.Text(text) { Role = TypeRole.Note }).ToSeq()
                : []);

    // --- [OVERVIEW]

    private View Overview(Context context, Interaction.Navigate navigation, Option<LinkedCursor> cursor)
        => navigation.Overview(_layers.Filter(static layer => layer.Shown).Map<View>(layer => new View.Plotted(layer.Series.Plane.IfNone(_rest),
                Outlined(context, layer).Map(mark => new Pinned(_rest.Center, mark))) {
            Key = layer.Series.Key,
            Style = ElementStyle.None with { Opacity = layer.Series.Opacity, States = layer.Series.Layout.States },
        }.Grown())
            + (from bound in _chart.Range
               from range in bound.Value.Bind(identity)
               where range.Compatible(_rest, _chart.Channel)
               select (View)range.Traced).ToSeq()
            + cursor.Filter(held => held.Compatible(_rest, _chart.Channel)).ToSeq().Bind(held => _rest.Dimensions.Map<View>(dimension =>
                Line(dimension.Along, dimension.Along.Of(held.At))))
            + Scrubber.Needle(_chart.Playhead, Primary(_rest).Along)) with {
            Style = new(StyleRole.Well) { Rules = Rules },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Image,
                Label = _format.Listed(AxisRange.Ends.Map(end =>
                    _plane.Spoken(_plane.Dimensions.Fold(Vector2.Zero, (at, held) => held.Along.With(at, end.Get(held.Axis.Domain))), _format))),
            },
        };

    private Seq<View> Outlined(Context context, Layer layer)
        => layer.Traced.Map(figure => Seq<View>(Traced(layer, figure) with { Inspect = false })).IfNone(() => {
            Seq<(Observation Of, HashSet<StyleState> States)> rows = layer.Observations.Choose(held => States(layer, held).Map(states => (held, states))).Strict();
            return rows.IsEmpty ? []
                : layer.Series.Overview.Map(draw => Seq(Swatch(layer, draw(rows.Map(static row => row.Of)), [], None)))
                    .IfNone(() => rows.ForAll(static row => row.Of.Plotted.IsSome)
                        ? rows.Choose(row => row.Of.Plotted.Map(figure => Swatch(layer, figure, row.States, row.Of.Value)))
                        : Summarized(context, layer, rows));
        });

    private View Swatch(Layer layer, Figure figure, HashSet<StyleState> states, Option<double> value)
        => new View.Mark(figure) {
            Inspect = false,
            Style = new(layer.Series.Role | Some(StyleRole.Series)) {
                Series = Data(layer, value), States = states, Rules = figure is Figure.Points ? s_points : StyleSheet.Empty,
            },
        };

    private Seq<View> Summarized(Context context, Layer layer, Seq<(Observation Of, HashSet<StyleState> States)> rows) {
        int capacity = float.IsFinite(context.Width) ? int.Max(1, int.CreateSaturating(context.Width / context.Theme.Control)) : 1;
        return toSeq(rows.GroupBy(static row => row.States).OrderBy(static group => group.Key.Contains(StyleState.Chosen))).Bind(group => {
            Seq<Observation> held = toSeq(group).Map(static row => row.Of).Strict();
            (Seq<Observation> regions, Seq<Observation> points) = held.Partition(static item => item.Extent.Exists(static box => box.Width > 0f || box.Height > 0f));
            bool detail = group.Key.Contains(StyleState.Chosen) || regions.Count <= capacity;
            Seq<View> areas = detail
                ? regions.Choose(item => item.Extent.Map(box => Swatch(layer, Boxed(box), group.Key, item.Value)))
                : regions.Choose(static item => item.Extent).Fold(Option<SKRect>.None, static (prior, next) => prior.Map(box => SKRect.Union(box, next)) || Some(next))
                    .Map(box => Swatch(layer, Boxed(box), group.Key.TryAdd(StyleState.Muted), None)).ToSeq();
            return areas + toSeq((detail ? points : held).Choose(item => item.Center.Map(at => (At: at, Color: Snapped(item.Value))))
                .GroupBy(static row => row.Color).Select(bucket => Swatch(layer, new Figure.Points(toSeq(bucket.Select(static point => point.At))), group.Key, bucket.Key)));
        }).Strict();

        Option<double> Snapped(Option<double> value)
            => from color in _color.Filter(_ => layer.Series.Color.IsNone)
               from sample in value
               let fraction = color.Axis.Fraction((float)sample)
               where float.IsFinite(fraction)
               select (double)color.Axis.Value(float.Round(float.Clamp(fraction, 0f, 1f) * capacity, MidpointRounding.ToEven) / capacity);

        Figure Boxed(SKRect box)
            => _rest is PlotPlane.Track track
                ? AxisRange.Validated(track.Along.Of(box.Location), track.Along.End(box)).Map<Figure>(span => Figure.Region.Across(track.Along, span)).IfFail(_ => Diagonal(box))
                : Figure.Region.Spanning(box).Map<Figure>(static region => region).IfNone(() => Diagonal(box));

        static Figure Diagonal(SKRect box) => new Figure.Path([new Vector2(box.Left, box.Top), new Vector2(box.Right, box.Bottom)]);
    }

    // --- [DESCRIPTION]

    internal ChartTable Table
        => new(_title, _plane, _layers.Filter(static layer => layer.Shown).Map(layer => new SeriesTable(layer.Series.Key, layer.Series.Name,
            layer.Series.Unit || layer.Plane.Dimension(PhysicalAxis.Vertical).Bind(static axis => axis.Unit),
            layer.Traced.Map(figure => figure.Summarize(layer.Series.Name, layer.Plane, _format)).IfNone(() => layer.Spoken.Summarize(layer.Series.Name, layer.Plane, _format) with {
                Distribution = Summary.Of(Samples.Immutable([.. layer.Observations.Choose(static held => held.Value).Map(static value => (float)value)])).ToOption(),
            }),
            layer.Traced.Map(figure => figure.Tabular(layer.Plane, _format).Map(row => row with { Key = layer.Series.Keys.At(row.Index) }).Strict())
                .IfNone(() => layer.Observations.Map(static (held, index) => (Of: held, Index: index)).Choose(row => row.Of.Center.Map(at => new TabularDatum(row.Index, at,
                    row.Of.Value.Map(static value => (float)value), row.Of.Value.Map(Written).IfNone(() => layer.Plane.Spoken(at, _format))) { Key = row.Of.Key })).Strict()),
            layer.Series.Binned)).Strict(), Cursor);

    private ChartDescription Described(Seq<Guide> guides, Option<LinkedCursor> cursor) {
        Seq<Layer> shown = _layers.Filter(static layer => layer.Shown).Strict();
        Seq<AxisDescription> axes = _plane.Dimensions.Map(held => new AxisDescription(
            guides.Filter(guide => guide.Along == held.Along && guide.Axis.IsNone).Choose(static guide => guide.Title).Head || held.Axis.Name,
            held.Axis) { Along = held.Along })
            + guides.Choose(static guide => guide.Axis.Map(axis => new AxisDescription(guide.Title || axis.Name, axis) { Along = guide.Along }));
        Seq<string> notes = shown.Map(layer => _format.Listed(
                layer.Spoken.Describe(layer.Series.Name, layer.Plane, _format).Description.Cons(layer.Series.Binned.Map(Counted).IfNone([]))))
            + cursor.Map(held => s_messages.Write(_format.Culture, "Chart.Cursor", ("position", _plane.Spoken(held.At, _format)))).ToSeq();
        return new(_title, axes, shown.Map(static layer => new SeriesDescription(layer.Series.Name, layer.Spoken))) {
            Summary = notes.IsEmpty ? None : string.Join("; ", notes),
        };

        Seq<string> Counted(Histogram histogram)
            => histogram.TotalCount is 0 ? [s_messages.Write(_format.Culture, "Chart.Missing")]
                : s_messages.Write(_format.Culture, "Chart.InRange", ("count", histogram.InRangeCount))
                    .Cons(Seq<(string Key, int Count)>(("Chart.Underflow", histogram.Underflow.Count), ("Chart.Overflow", histogram.Overflow.Count), ("Chart.Invalid", histogram.Invalid.Count))
                        .Filter(static held => held.Count > 0).Map(held => s_messages.Write(_format.Culture, held.Key, ("count", held.Count))));
    }
}
