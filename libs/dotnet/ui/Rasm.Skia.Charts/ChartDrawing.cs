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
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ChartDrawing {
    private sealed record Layer(Chart Chart, Series Series, uint Ordinal, bool Shown, PlotFrame Frame, Lazy<Fin<Marks>> Placed) {
        internal Marks Marks => Placed.Value.IfFail(static _ => Seq<Observation>());
        internal Option<PhysicalAxis> Along => Frame.Plane is PlotPlane.Track track ? Some(track.Along) : None;
        internal KeyedIndex<Observation> Index => field ??= SpatialIndex.Cached(Series.Marks, (Along, Series.Placement.Map(_ => Frame)),
            () => new KeyedIndex<Observation>(Marks.Observations, static held => held.Key,
                held => held.Box.Map(box => Along.Map(axis => axis.Map(horizontal: new SKRect(box.Left, 0f, box.Right, 0f), vertical: new SKRect(box.Top, 0f, box.Bottom, 0f))).IfNone(box))));
        internal Seq<KeyedEntry<Observation>> Observations => Index.Entries.Filter(Visible);
        internal Seq<Key> Keys => Marks.Traced.IsSome ? [Series.Key] : Observations.Map(static row => row.Key);
        internal Figure Spoken => field ??= Marks.Traced.IfNone(() => new Figure.Points(Observations.Choose(static row => row.Item.Center).Strict()));

        internal Seq<KeyedEntry<Observation>> Matching(Seq<Key> keys)
            => toSeq(keys.Bind(Index.OrdersOf).Order()).Map(order => Index.Entries[order]).Filter(Visible);

        private bool Visible(KeyedEntry<Observation> row) => Chart.Shows(row.Key, Series.Key, row.Item.Value);
    }

    private readonly record struct Reading(Layer Layer, Option<Observation> Of, DataPoint Datum) {
        internal string Name => Of.Map(static held => held.Name.IfNone(held.Key.Identifier)).IfNone(Layer.Series.Name);
    }

    private static readonly Messages s_messages = Messages.Of(typeof(Chart).Assembly);
    private static readonly StyleSheet s_points = new(HashMap((StyleRole.Series, ViewStyle.Empty with { Strokes = Seq(new Stroke(new ColorValue.Data())) })));
    private static readonly Grips<Vector2> s_scrub = Grips.Fixed([Lens.identity<Vector2>()]);

    private readonly Chart _chart;
    private readonly QuantityFormat _format;
    private readonly string _title;
    private readonly PlotPlane _rest;
    private readonly PlotPlane _plane;
    private readonly PlotFrame _frame;
    private readonly PlotPlane.Track _primary;
    private readonly Option<Interaction.Navigate> _navigation;
    private readonly Option<ColorAxis> _color;
    private readonly Selection _visible;
    private readonly HashSet<Key> _chosen;
    private readonly Seq<Layer> _layers;
    private readonly Seq<Layer> _shown;

    internal ChartDrawing(Chart chart, Selection visible, HashSet<Key> active, QuantityFormat format, PlotPlane fitted, Seq<Series> arranged, SKSize room, Option<BuildContext> context) {
        Option<Interaction.Navigate> navigation = chart.Tools.Choose(static tool => tool is Interaction.Navigate held ? Some(held) : None).Head;
        (_chart, _format, _visible) = (chart, format, visible);
        _rest = navigation.Bind(static held => held.Plane.Default).IfNone(fitted);
        _plane = navigation.Bind(static held => held.Plane.Value).IfNone(_rest);
        _frame = Framed(_plane, room);
        _primary = Primary(_plane);
        _navigation = navigation.Map(held => held with { Plane = held.Plane with { Value = Some(_plane), Default = Some(_rest) } });
        _color = chart.Color.Map(color => color.Window.Filter(_ => chart.RescalesColor).Bind(color.Axis.WithDomain).Map(axis => color with { Axis = axis }).IfNone(color));
        _chosen = toHashSet(Selection.Of(chart.Chosen).Ordered);
        (Seq<Series> listed, Seq<Series> unlisted) = arranged.Partition(Listed);
        HashMap<Key, uint> ordinals = toHashMap((listed + unlisted).Map(static (held, index) => (held.Key, (uint)index)));
        _layers = _color.Fold(arranged, static (series, color) =>
            series.Map(held => held.Plotted.Map(figure => held.Replotted(figure.Colored(color.Axis))).IfNone(held)))
            .Map(held => {
                PlotFrame frame = held.Plane.Map(own => Framed(Following(own), room)).IfNone(_frame);
                return new Layer(chart, held, ordinals[held.Key], active.Contains(held.Key), frame, new(() => held.In(frame, context)));
            }).Strict();
        _shown = _layers.Filter(static layer => layer.Shown).Strict();
        _title = chart.Title.IfNone(() => format.Listed(_shown.Map(static layer => layer.Series.Name)));
        HasAxes = _layers.IsEmpty || _layers.Exists(layer => layer.Series.Placement.Match(
            Some: static placement => placement.Points.IsSome,
            None: () => layer.Series.Marks.Current.IsSome || chart.Plane.IsSome || (chart.X, chart.Y, layer.Series.X, layer.Series.Y) is not (null, null, null, null)
                || chart.Tools.Exists(static tool => tool is Interaction.Navigate { Plane: { Value.IsSome: true } or { Default.IsSome: true } })));
    }

    internal Seq<(Series Series, PlotFrame Frame, uint Ordinal, Option<ColorAxis> Color)> Plots => _shown.Map(layer => (layer.Series, layer.Frame, layer.Ordinal, _color));

    private bool HasAxes { get; }
    private StyleSheet Rules => _color.Map(static color => color.Rules).IfNone(StyleSheet.Empty);

    private PlotPlane Following(PlotPlane own)
        => own is PlotPlane.Cartesian ? own.Dimensions.Filter(held => _rest.Dimension(held.Along) == Some(held.Axis)).Fold(own, (plane, held) =>
            _plane.Dimension(held.Along).Bind(axis => plane.WithDomain(held.Along, axis.Domain)).IfNone(plane)) : own;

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

    private static Seq<Positioned> Covering(Seq<View> views) => views.Map<Positioned>(static view => view);
    private static Positioned Labeled(Vector2 at, View label) => new(at, label) { Align = UnitPoint.Center };

    // --- [PLOT]

    internal View Build(BuildContext context) {
        Option<Bound<Option<LinkedCursor>>> writing = _chart.Cursor.Filter(static bound => bound.Settable);
        Option<Nearest> cursor = _chart.Cursor.Bind(static bound => bound.Value).Bind(identity).Bind(Found)
            || _chart.Tools.Choose(static tool => tool is Bound<Vector2> scrub ? scrub.Value : None).Head.Filter(Figure.Placeable)
                .Map(at => new Nearest([], default) { Position = _plane.Constrained(at), Channel = _chart.Channel });
        Seq<AxisGuide> guides = _chart.Guides.IfNone(() => HasAxes ? _plane.Dimensions.Map(static held => new AxisGuide(held.Along)) : []);
        Seq<Positioned> interior = _chart.Backgrounds
            + Covering(Stacked().Cons(_shown.Choose(static layer => layer.Series.LabelAt.Map(at =>
                new View.Plotted(layer.Frame.Plane, Labeled(at, new View.Text(layer.Series.Name) { Role = TypeRole.Label })).Grown()))))
            + _chart.Annotations
            + Covering(Scrubber.Needle(_chart.Playhead, _primary.Along))
            + _chart.Tools.Bind(tool => tool switch {
                Brush brush => [brush.Drawn(_plane)],
                MeasuredPath measurement => [Measured(measurement)],
                ImageMark mark => [Covered(mark)],
                null or Interaction or Bound<Vector2> => Seq<Positioned>(),
            })
            + Covering(Brushed(_plane, editable: true).ToSeq() + cursor.Filter(_ => writing.IsNone || context.Hovered.IsNone).Map(held => Read(held, linked: true)).ToSeq());
        Seq<Interaction.Drag> drags = _chart.Tools.Choose(static tool => tool switch {
            Interaction.Drag drag => Some(drag),
            Bound<Vector2> scrub => Some<Interaction.Drag>(new Interaction.Drag<Vector2>(scrub, s_scrub) { Ground = CursorShape.Crosshair }),
            null or Interaction or Brush or MeasuredPath or ImageMark => None,
        }).Strict();
        Option<Interaction> pressed = _chart.Tools.Choose(static tool => tool is Interaction held and not (Interaction.Navigate or Interaction.Drag) ? Some(held) : None).Head
            || _navigation.Map<Interaction>(static held => held);
        View plot = new View.Plotted(_plane, drags.IsEmpty ? interior
            : [drags.Fold(new View.Plotted(_plane, interior).Grown(), (held, drag) => drag.Drawn(_plane, held).Grown())]) {
            Width = Sizing.Fill,
            Style = _chart.PlotStyle with { Rules = Rules.Combine(_chart.PlotStyle.Rules) },
            Behavior = Behavior.None with { Interaction = pressed },
            Accessibility = new() { Role = AccessibilityRole.Image, Label = _title, Chart = Described(guides, cursor) },
            Guides = guides,
            Hovered = _chart.Hovered,
            Pointed = writing
                .Map<Func<Option<Nearest>, IO<Unit>>>(bound => nearest => _chart.Pointed.Map(report => report(nearest)).IfNone(unitIO)
                    .Bind(_ => bound.Write(EditPhase.Preview, nearest.Bind(Linked))))
                || _chart.Pointed,
            Crosshair = Some<Func<Nearest, View>>(nearest => Read(nearest, linked: false)),
        };
        Seq<View> strips = _chart.Playhead.Filter(static head => head.Settable).Map(head => new Scrubber(_primary, head) {
            Domain = _chart.Sequence,
            Bounds = _navigation.Bind(static held => held.Bounds).Bind(bounds => bounds.Dimension(_primary.Along)).Map(static bound => bound.Domain)
                || _chart.Sequence.Bind(static held => held.DisplayRange) || Some(Primary(_rest).Axis.Domain),
        }.Stretched(_primary.Along)).ToSeq()
            + Ruled.Map(track => new View.Plotted(track, new View.Mark(new Figure.Region()) { Inspect = false, Style = StyleRole.Track }) {
                Style = StyleRole.Hud, Guides = [new AxisGuide(track.Along)],
            }.Stretched(track.Along)).ToSeq();
        Seq<View> panels = Panels(context, cursor);
        View charted = panels.IsEmpty ? plot : new View.Layers(plot.Cons(panels));
        return strips.IsEmpty ? charted : new View.Flex(_primary.Along.Cross, charted.Grown().Cons(strips)).Grown();
    }

    // --- [LAYERS]

    private View Stacked() {
        return _chart.Chosen.Filter(static chosen => chosen.Settable).Match(
            Some: chosen => new Interaction.Choose(_shown.Bind(static layer => layer.Keys).Distinct().Strict(), chosen).Drawn(Members),
            None: () => Members(static (view, _) => view));

        View Members(Func<View, Key, View> member)
            => new View.Plotted(_plane, Covering(_layers.Filter(layer => Draws(layer.Shown, layer.Series.Key)).Map(layer => layer.Series.Placement.IsNone
                ? Layered(layer, layer.Marks, member)
                : new View.Adaptive(room => {
                    PlotFrame frame = Framed(layer.Frame.Plane, new SKSize(room.Width, room.Height));
                    return Layered(layer, frame == layer.Frame ? layer.Marks : layer.Series.In(frame, room).IfFail(_ => layer.Marks), member);
                }).Grown()))).Grown();
    }

    private View Layered(Layer layer, Marks marks, Func<View, Key, View> member) {
        Series series = layer.Series;
        View plotted = new View.Plotted(layer.Frame.Plane, marks.Traced.Map(figure =>
            States(layer, series.Key, series.Value).Map<Positioned>(states => member(Traced(layer, figure, states, series.Value) with {
                Key = series.Key,
                Inspect = layer.Shown,
                Accessibility = new() { Label = series.Name },
            }, series.Key)).ToSeq()).IfNone(() => Seen(layer, marks.Observations).Bind(held => States(layer, held.Key, held.Value).ToSeq().Bind(states =>
                new Positioned(held.Center.IfNone(layer.Frame.Plane.Center), member(Faced(layer, held, states), held.Key))
                    .Cons((from label in series.Labels from at in held.Center select Labeled(at, label(held))).ToSeq()))))) {
            Style = ElementStyle.None with { Opacity = series.Opacity, States = series.Marks.States },
        }.Grown();
        return marks.Traced.IsSome ? plotted : plotted with { Key = series.Key, Accessibility = new() { Role = AccessibilityRole.Group, Label = series.Name } };
    }

    private Seq<Observation> Seen(Layer layer, Seq<Observation> observations) {
        return layer.Series.Placement.IsSome ? observations : layer.Index.Query(Window(), _chosen).Map(static entry => entry.Item);

        Option<SKRect> Window() {
            Seq<(PhysicalAxis Along, Axis Axis)> dimensions = layer.Frame.Plane.Dimensions.Strict();
            return layer.Frame.Plane is PlotPlane.Cartesian or PlotPlane.Track
                && dimensions.ForAll(static held => !held.Axis.Periodic && held.Axis is not Axis.Continuous { Mapping.IsSome: true })
                ? Some(dimensions.Fold(SKRect.Empty, (box, held) => {
                    (float low, float high) = held.Axis.Domain.Widened(_chart.Overscan);
                    return layer.Along.IsSome || held.Along == PhysicalAxis.Horizontal ? box with { Left = low, Right = high } : box with { Top = low, Bottom = high };
                }))
                : None;
        }
    }

    private Option<HashSet<StyleState>> States(Layer layer, Key key, Option<double> value) {
        bool shown = layer.Shown && _chart.Shows(key, layer.Series.Key, value);
        HashSet<StyleState> states = shown ? [] : [StyleState.Muted];
        return Some(_chosen.Contains(key) ? states.TryAdd(StyleState.Chosen) : states)
            .Filter(_ => Draws(shown, key));
    }

    private bool Draws(bool shown, Key key) => (shown || _chart.WhenHidden.DrawsMuted) && !_chart.Hidden.Contains(key);

    private DataSeries Data(Layer layer, Option<double> value) {
        DataSeries data = new(layer.Ordinal) { Color = layer.Series.Color, Value = value };
        return _color.Map(color => color.Placed(data)).IfNone(data);
    }

    private View.Mark Traced(Layer layer, Figure figure, HashSet<StyleState> states, Option<double> value, Option<StyleRole> role = default)
        => new(figure) { Inspect = false, Style = new(role | layer.Series.Role | Some(StyleRole.Series)) { Series = Data(layer, value), States = states } };

    private View Faced(Layer layer, Observation held, HashSet<StyleState> states) {
        View face = held.Face switch {
            null => View.Empty,
            Figure figure => new View.Mark(figure) { Inspect = !states.Contains(StyleState.Muted) },
            Func<View> draw => draw(),
        };
        return face with {
            Key = held.Key,
            Accessibility = face.Accessibility with { Label = face.Accessibility.Label || held.Name },
            Style = (face.Style with {
                Role = face.Style.Role | held.Role | layer.Series.Role | Some(StyleRole.Series),
                States = face.Style.States + states,
                Series = Data(layer, held.Value || layer.Series.Value),
            }).Combine(layer.Series.Styled(held)),
        };
    }

    // --- [CURSOR]

    private Option<View> Brushed(PlotPlane plane, bool editable) {
        return from bound in _chart.Range
               from current in bound.Value
               where HasAxes
               let channel = (current.Map(static held => held.Channel) || _chart.Channel).IfNone(() => new PlotChannel(bound.Key, _primary.Along) { Unit = _primary.Axis.Unit })
               where channel.Compatible(plane, _chart.Channel)
               from view in editable && bound.Settable ? Some(Editing(bound, channel)) : current.Map<View>(held =>
                   new View.Mark(Figure.Region.Across(channel.Along, held.Range)) { Inspect = false, Style = StyleRole.Selection })
               select view;

        View Editing(Bound<Option<(AxisRange Range, PlotChannel Channel)>> bound, PlotChannel channel) {
            Axis axis = plane.Ruler(channel.Along);
            Bound<PlotPlane> range = bound.Focused(
                held => held.Map(active => (PlotPlane)new PlotPlane.Track(active.Channel.Along, plane.Ruler(active.Channel.Along).WithDomain(active.Range).IfNone(active.Range))),
                (held, track) => (from active in held from moved in track.Dimension(active.Channel.Along) select Some((Range: moved.Domain, active.Channel)))
                    .ToFin(Fault.Of(ChartReason.Missing, channel.Id.Identifier)));
            return new View.Plotted(plane, range.Value.Map<Positioned>(_ => new Brush(range).Drawn(plane)).ToSeq()) {
                Key = bound.Key,
                Behavior = Behavior.None with {
                    Interaction = new Interaction.Trace((points, phase) => bound.Write(phase,
                    from first in points.Head
                    from last in points.Last
                    let start = channel.Along.Of(first.At)
                    let end = channel.Along.Of(last.At)
                    from span in axis.Bands.Match(
                        Some: bands => bands.BandAt(float.Min(start, end)).Bind(low => bands.BandAt(float.Max(start, end))
                            .Bind(high => AxisRange.Validated(low.Low, high.High).ToOption())),
                        None: () => AxisRange.Validated(start, end).ToOption())
                    select (span, channel)))
                },
            }.Grown();
        }
    }

    private Option<Nearest> Found(LinkedCursor cursor) {
        Option<Layer> source = cursor.Point.Bind(point => _shown.Find(layer => layer.Series.Key == point.Series));
        Option<PlotChannel> target = _chart.Channel || source.Bind(static layer => layer.Series.Channel);
        return (from key in cursor.Point.Bind(static point => point.Key)
                from layer in source
                where cursor.Channel.Match(Some: channel => channel.Compatible(_plane, target), None: () => target.IsNone)
                from read in layer.Marks.Traced.Match(
                    Some: figure => layer.Series.Keys.Position(key).Bind(index => figure.Data.Find(held => held.Index == index)).Map(datum => (layer.Series.Key, Datum: datum)),
                    None: () => layer.Matching([key]).Choose(row => row.Item.Center.Map(at => (Key: key, Datum: new DataPoint(row.Order, at)))).Head)
                select new Nearest([], HashMap(read)) { Position = OnPlane(layer, read.Datum.Value, None), Channel = target })
            || cursor.At.Filter(_ => HasAxes && cursor.Compatible(_plane, target)).Map(at =>
                new Nearest([], toHashMap(cursor.Point.Filter(point => source.Exists(layer => layer.Marks.Traced.IsSome && (point.Key.IsNone || layer.Series.Keys.IsEmpty)))
                    .Map(static point => (point.Series, point.Datum)).ToSeq())) { Position = at, Channel = cursor.Channel });
    }

    private Option<LinkedCursor> Linked(Nearest nearest) {
        Option<Reading> read = Readings(nearest).Head;
        return Some(new LinkedCursor {
            At = (read.Map(held => OnPlane(held.Layer, held.Datum.Value, nearest.Position)) || nearest.Position).Filter(_ => HasAxes),
            Channel = _chart.Channel || read.Bind(static held => held.Layer.Series.Channel) || nearest.Channel,
            Point = read.Map(static held => (held.Layer.Series.Key, held.Datum, held.Of.Map(static observation => observation.Key) || held.Layer.Series.Keys.At(held.Datum.Index))),
        }).Filter(static held => held.At.IsSome || held.Point.IsSome);
    }

    private Seq<Reading> Readings(Nearest nearest)
        => _shown.Bind(layer => layer.Marks.Traced.IsSome
            ? nearest.Data.Find(layer.Series.Key).Map(datum => new Reading(layer, None, datum)).ToSeq()
            : layer.Matching(nearest.Data.Keys.ToSeq()).Map(row => new Reading(layer, row.Item, nearest.Data[row.Key])));

    private Vector2 OnPlane(Layer layer, Vector2 at, Option<Vector2> pointer)
        => ReferenceEquals(layer.Frame, _frame) ? at
            : layer.Frame.Matrix == _frame.Matrix ? _plane.Value(layer.Frame.Plane.ProjectedUnit(at))
            : (pointer || _frame.Valued(layer.Frame.Point(at))).IfNone(at);

    private View Read(Nearest nearest, bool linked)
        => _chart.Readout.Map(render => render(_plane, nearest)).IfNone(() => {
            Seq<(Reading Reading, Vector2 At)> read = Readings(nearest).Map(held => (held, OnPlane(held.Layer, held.Datum.Value, nearest.Position))).Strict();
            Seq<(Vector2 At, View Card)> tips = read.Choose(held => held.Reading.Of.Bind(static observation => observation.Tip).Map(tip =>
                (_plane.Constrained(held.At), (View)new View.Flex(PhysicalAxis.Vertical, tip()) { Style = StyleRole.Tooltip }))).Strict();
            return (tips, read) switch {
                ([var first, ..], _) => _plane is PlotPlane.Polar or PlotPlane.Track
                    ? new View.Flex(PhysicalAxis.Vertical, tips.Map(static tip => tip.Card)) { Align = _plane.ReadoutAlign(first.At) }.Grown()
                    : new View.Plotted(_plane, tips.Map(static tip => Labeled(tip.At, tip.Card))).Grown(),
                (_, [var first, ..]) => Crosshair(nearest.Position.Filter(_ => linked).IfNone(first.At), read.Map(held => (held.Reading.Name, Valued(held.Reading)))),
                _ => nearest.Position.Filter(_ => linked).Map(at => Crosshair(at, [(_title, _plane.Spoken(at, _format))])).IfNone(View.Empty),
            };
        });

    private string Valued(Reading held)
        => (held.Layer.Marks.Traced.Map(figure => figure.Spoken(held.Layer.Frame.Plane, held.Datum, _format)) || held.Of.Bind(static observation => observation.Value).Map(value => Written(value)))
            .IfNone(() => held.Layer.Frame.Plane.Spoken(held.Datum.Value, _format));

    private string Written(double value) => _color.Map(color => color.Axis.Spoken((float)value, _format)).IfNone(() => _format.Write(new Notation.Number(), value));

    private View Crosshair(Vector2 raw, Seq<(string Name, string Value)> rows) {
        Vector2 at = _plane.Constrained(raw);
        return new View.Layers(
            new View.Plotted(_plane, Covering(_plane.Dimensions.Filter(held => _chart.CrosshairAxes.Match(
                    Some: axes => axes.Contains(held.Along), None: () => _plane is PlotPlane.Track or PlotPlane.Polar || held.Along == PhysicalAxis.Horizontal))
                .Map<View>(held => Line(held.Along, held.Along.Of(at))))).Grown(),
            new View.Flex(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Vertical, rows.Map(static row => (View)new View.Flex(PhysicalAxis.Horizontal,
                new View.Text(row.Name) { Role = TypeRole.Label },
                new View.Text(row.Value) { Role = TypeRole.Value }) { Baseline = Baseline.Cap })) { Style = StyleRole.Readout }) { Align = _plane.ReadoutAlign(at) }.Grown()).Grown();
    }

    private static View.Mark Line(PhysicalAxis along, float at) => new(Figure.Grid.At(along, at)) { Inspect = false, Style = StyleRole.Crosshair };

    // --- [MEASURES]

    private Notation Lengths
        => (_chart.DistanceNotation || _plane.Dimension(_plane is PlotPlane.Polar ? PhysicalAxis.Vertical : _primary.Along).Bind(static axis => axis.Notation))
            .IfNone(static () => new Notation.Number());

    private Option<PlotPlane.Track> Ruled
        => from along in Some(_primary.Along).Filter(_ => _chart.Ruler)
           let radial = _plane is PlotPlane.Polar
           let origin = new Vector2(0.5f)
           let start = radial ? origin : along.With(origin, 0f)
           let end = (radial ? PhysicalAxis.Horizontal : along).With(origin, 1f)
           from range in AxisRange.Validated(0f, _chart.Distance(_plane.Value((SKPoint)start), _plane.Value((SKPoint)end))).ToOption()
           select new PlotPlane.Track(along, new Axis.Continuous(range, Lengths));

    private View Measured(MeasuredPath measurement)
        => new Interaction.Drag<Seq<Vector2>>(measurement.Points, Grips.Indexed(Lens.identity<Seq<Vector2>>()))
            .Drawn(_plane, measurement.Points.Value.Map(points => {
                bool closed = measurement.Closed && points.Count > 2;
                Seq<Vector2> vertices = closed && points.Head != points.Last ? points + points.Head.ToSeq() : points;
                return Seq<View>(new View.Mark(new Figure.Path(points) { Closed = closed }) { Inspect = false, Style = StyleRole.Crosshair })
                    + vertices.Zip(vertices.Skip(1)).Filter(static ends => ends.First != ends.Second).Choose(ends =>
                        Some(_chart.Distance(ends.First, ends.Second)).Filter(float.IsFinite).Map<View>(length =>
                            new View.Mark(new Figure.Label(new Figure.Path([ends.First, ends.Second]), [_format.Write(Lengths, length)])) { Inspect = false, Style = StyleRole.Label }));
            }).IfNone([])).Grown();

    private Positioned Covered(ImageMark mark) {
        (Vector2 low, Vector2 extent) = _rest.Dimensions.Fold((Low: Vector2.Zero, Extent: Vector2.One), static (area, held) =>
            (held.Along.With(area.Low, held.Axis.Domain.Low), held.Along.With(area.Extent, float.Abs(held.Axis.Domain.Span))));
        return new Positioned(low, mark.Drawn(extent)) { Span = extent };
    }

    // --- [PANELS]

    private Seq<View> Panels(BuildContext context, Option<Nearest> cursor) {
        Seq<View> choices = _navigation.Filter(_ => !_chart.Saved.IsEmpty).Map<View>(navigation => new ChoiceField<PlotPlane>(navigation.Plane) {
            Offered = _chart.Saved.Map(static saved => saved.Plane),
            Face = plane => new Item<PlotPlane>(_chart.Saved.Find(saved => saved.Plane == plane).Map(static saved => saved.Name).IfNone(() => plane.Spoken(plane.Center, _format))),
        }).ToSeq();
        Seq<(UnitPoint At, View View)> legend = (
            from placement in _chart.Legend
            let listed = _layers.Filter(layer => Listed(layer.Series)).Strict()
            let entries = listed.Count > 1 || _chart.Shown.IsSome ? listed : Seq<Layer>()
            where !entries.IsEmpty || _chart.Color.IsSome
            let panel = new Legend(entries.Map(layer => new LegendEntry(layer.Series.Key, layer.Series.Name) {
                Figure = (layer.Series.Legend || layer.Marks.Traced).IfNone(static () => new Figure.Region()),
                Role = layer.Series.Role, Color = layer.Series.Color, Value = layer.Series.Value.Filter(_ => _color.IsNone),
            })) {
                Along = placement.Swatches, RampAxis = placement.Ramp, Color = _chart.Color,
                Shown = _chart.Shown.IfNone(() => Bound.ReadOnly(new Key.Named(nameof(Chart.Shown)), _title, _visible)) with { Value = _visible },
            }
            select (placement.At, View: panel.Color.IsSome ? panel.Stretched(placement.Ramp) : panel)).ToSeq();
        Seq<(UnitPoint At, View View)> held = (from at in _chart.Zooms from navigation in _navigation select (At: at, View: navigation.Zooms)).ToSeq()
            + _chart.Controls
            + (choices + (_shown.Choose(static layer => layer.Placed.Value.Match(
                        Succ: _ => layer.Series.Marks is Content<Marks>.Pending pending ? Some<View>(new ProgressIndicator(pending.Work.IfNone(new Progress.Waiting()))) : None,
                        Fail: static error => Some(Chart.Refused(error))))
                    + (_shown.ForAll(static layer => layer.Series.Marks is Content<Marks>.Empty)
                        ? _shown.Choose(static layer => layer.Series.Marks.Message).Head.Map<View>(static text => new View.Text(text) { Role = TypeRole.Note }).ToSeq()
                        : [])).Distinct()).Map(view => (At: _chart.StatusAlign, View: view))
            + _chart.Pointer.Map(at => (At: _chart.PointerAlign, View: (View)new View.Text(_plane.Spoken(at, _format)) { Style = StyleRole.Readout })).ToSeq()
            + (from at in _chart.Minimap from navigation in _navigation select (At: at, View: Overview(context, navigation, cursor))).ToSeq();
        return toSeq((legend + held).GroupBy(static panel => panel.At, static panel => panel.View)).Map(anchored => {
            Seq<View> listed = legend.Filter(panel => panel.At == anchored.Key).Map(static panel => panel.View);
            Seq<View> hud = toSeq(anchored.Skip(listed.Count)).Strict();
            View Stacked(Seq<View> labels) => new View.Flex(PhysicalAxis.Vertical, labels
                + (hud.IsEmpty ? [] : Seq<View>(new View.Flex(PhysicalAxis.Vertical, hud) { Style = StyleRole.Hud }))) {
                Align = anchored.Key,
            }.Grown();
            return listed.IsEmpty || hud.IsEmpty ? Stacked(listed)
                : new View.Fitted(Stacked(listed), Stacked(listed.Map(static view => view.Stretched(PhysicalAxis.Vertical)))) { Along = PhysicalAxis.Vertical }.Grown();
        }).Strict();
    }

    // --- [OVERVIEW]

    private View Overview(BuildContext context, Interaction.Navigate navigation, Option<Nearest> cursor)
        => navigation.Overview(_shown.Map(layer => new View.Plotted(layer.Series.Plane.IfNone(_rest), Covering(Outlined(context, layer).Map(static mark => (View)(mark with {
            Style = mark.Style with { Rules = mark.Figure is Figure.Points ? s_points : StyleSheet.Empty },
        })))) { Key = layer.Series.Key, Style = ElementStyle.None with { Opacity = layer.Series.Opacity, States = layer.Series.Marks.States } }.Grown())
            + Brushed(_rest, editable: false).ToSeq()
            + cursor.Bind(static held => held.Position).ToSeq().Bind(at => _rest.Dimensions.Map<View>(dimension => Line(dimension.Along, dimension.Along.Of(at))))
            + Scrubber.Needle(_chart.Playhead, Primary(_rest).Along)) with {
            Style = new(StyleRole.Well) { Rules = Rules },
            Accessibility = new() {
                Role = AccessibilityRole.Image,
                Label = _format.Listed(AxisRange.Ends.Map(end =>
                    _plane.Spoken(_plane.Dimensions.Fold(Vector2.Zero, (at, held) => held.Along.With(at, end.Get(held.Axis.Domain))), _format))),
            },
        };

    private Seq<View.Mark> Outlined(BuildContext context, Layer layer) {
        Seq<(Observation Of, HashSet<StyleState> States)> rows = layer.Marks.Observations.Choose(held => States(layer, held.Key, held.Value).Map(states => (held, states))).Strict();
        return (layer.Marks.Traced || layer.Series.Overview.Filter(_ => !rows.IsEmpty).Map(draw => draw(rows.Map(static row => row.Of))))
            .Map(figure => Seq(Traced(layer, figure, [], layer.Series.Value)))
            .IfNone(() => rows.ForAll(static row => row.Of.Traced.IsSome)
                ? rows.Choose(row => row.Of.Traced.Map(figure => Traced(layer, figure, row.States, row.Of.Value, row.Of.Role)))
                : toSeq(rows.GroupBy(static row => row.States).OrderBy(static group => group.Key.Contains(StyleState.Chosen)))
                    .Bind(group => Summarized(group.Key, toSeq(group).Map(static row => row.Of).Strict())));

        Seq<View.Mark> Summarized(HashSet<StyleState> states, Seq<Observation> held) {
            int capacity = float.IsFinite(context.Width) ? int.Max(1, int.CreateSaturating(context.Width / context.Theme.Control)) : 1;
            Seq<(Observation Of, SKRect Box)> regions = held.Choose(static item => item.Box.Filter(static box => box.Width > 0f || box.Height > 0f).Map(box => (item, box))).Strict();
            bool detail = states.Contains(StyleState.Chosen) || regions.Count <= capacity;
            return (detail
                    ? regions.Map(region => Traced(layer, Boxed(region.Box), states, region.Of.Value))
                    : [Traced(layer, Boxed(regions.Map(static region => region.Box).Aggregate(SKRect.Union)), states.TryAdd(StyleState.Muted), None)])
                + toSeq(held.Filter(item => !detail || item.Box.ForAll(static box => box is { Width: 0f, Height: 0f }))
                    .Choose(item => item.Center.Map(at => (At: at, Color: Snapped(item.Value, capacity))))
                    .GroupBy(static row => row.Color).Select(bucket => Traced(layer, new Figure.Points(toSeq(bucket.Select(static point => point.At))), states, bucket.Key)));
        }

        Option<double> Snapped(Option<double> value, int steps)
            => from color in _color.Filter(_ => layer.Series.Color.IsNone)
               from sample in value
               let fraction = color.Axis.Fraction((float)sample)
               where float.IsFinite(fraction)
               select (double)color.Axis.Value(float.Round(float.Clamp(fraction, 0f, 1f) * steps, MidpointRounding.ToEven) / steps);

        Figure Boxed(SKRect box)
            => (_rest is PlotPlane.Track track
                    ? AxisRange.Validated(track.Along.Of(box.Location), track.Along.End(box)).ToOption().Map(span => Figure.Region.Across(track.Along, span))
                    : Figure.Region.Spanning(box)).Map<Figure>(static region => region)
                .IfNone(() => new Figure.Path([new Vector2(box.Left, box.Top), new Vector2(box.Right, box.Bottom)]));
    }

    // --- [DESCRIPTION]

    internal Seq<(Series Series, string Summary, Option<Figure.Box> Distribution, Seq<(DataPoint Datum, Option<Key> Key, string Formatted)> Rows)> Table
        => _shown.Map(layer => (layer.Series with { Unit = layer.Series.Unit || layer.Frame.Plane.Dimension(PhysicalAxis.Vertical).Bind(static axis => axis.Unit) },
            layer.Spoken.Describe(layer.Series.Name, layer.Frame.Plane, _format),
            layer.Marks.Traced.IsSome ? layer.Spoken.Distribution
                : Figure.Box.Of(0f, Samples.Of(layer.Observations.Choose(static row => row.Item.Value))).ToOption(),
            layer.Marks.Traced.Map(figure => figure.Tabular(layer.Frame.Plane, _format).Map(row => (row.Datum, layer.Series.Keys.At(row.Datum.Index), row.Formatted)))
                .IfNone(() => layer.Observations.Choose(row => row.Item.Center.Map(at => (new DataPoint(row.Order, at) { Intensity = row.Item.Value.Map(static value => (float)value) },
                    Some(row.Key), row.Item.Value.Map(value => Written(value)).IfNone(() => layer.Frame.Plane.Spoken(at, _format))))))
                .Strict())).Strict();

    private ChartDescription Described(Seq<AxisGuide> guides, Option<Nearest> cursor) {
        Seq<(PhysicalAxis Along, Axis Axis, Option<string> Title)> axes = _plane.Dimensions.Map(held => (held.Along, held.Axis,
            Title: guides.Filter(guide => guide.Along == held.Along && guide.Axis.IsNone).Choose(static guide => guide.Title).Head || held.Axis.Name))
            + guides.Choose(static guide => guide.Axis.Map(axis => (guide.Along, Axis: axis, Title: guide.Title || axis.Name)));
        Seq<string> notes = _shown.Map(layer => _format.Listed(
                layer.Spoken.Describe(layer.Series.Name, layer.Frame.Plane, _format).Cons(layer.Series.Binned.Map(histogram => Counted(histogram)).IfNone([]))))
            + cursor.Bind(static held => held.Position).Map(at => s_messages.Write(_format.Culture, "Chart.Cursor", ("position", _plane.Spoken(at, _format)))).ToSeq();
        return new(_title, axes, _shown.Map(static layer => (Label: layer.Series.Name, Figure: layer.Spoken, layer.Frame.Plane))) {
            Summary = notes.IsEmpty ? None : string.Join("; ", notes),
        };

        Seq<string> Counted(Histogram histogram) {
            Seq<(string Key, int Count)> outside = [("Chart.Underflow", histogram.Underflow.Count), ("Chart.Overflow", histogram.Overflow.Count), ("Chart.Invalid", histogram.Invalid.Count)];
            Seq<(string Key, int Count)> inside = [histogram.TotalCount is 0 ? ("Chart.Missing", 0) : ("Chart.InRange", histogram.InRangeCount)];
            return (inside + outside.Filter(static held => held.Count > 0)).Map(held => s_messages.Write(_format.Culture, held.Key, ("count", held.Count)));
        }
    }
}
