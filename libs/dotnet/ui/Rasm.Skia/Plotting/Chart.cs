using System.Numerics;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;

namespace Rasm.Skia.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SampleIdentity(Key Series, int SampleIndex, Vector2 Data) {
    public Option<Key> Key { get; init; }
}

public sealed record PlotProbe(Vector2 Data, Option<PlotChannel> Channel = default, Option<SampleIdentity> Sample = default) {
    public bool Compatible(PlotPlane plane, Option<PlotChannel> targetChannel)
        => Figure.Placeable(Data)
            && Channel.Match(
                Some: channel => channel.Compatible(plane, targetChannel),
                None: () => targetChannel.IsNone && plane.Dimensions.ForAll(held => held.Axis.Contains(held.Axis.Domain, held.Along.Of(Data))));
}

public sealed record LinkedBrush(AxisRange Range, PlotChannel Channel) {
    public bool Compatible(PlotPlane plane, Option<PlotChannel> targetChannel) => Channel.Compatible(plane, targetChannel);

    internal View Drawn(PlotPlane plane, Bound<Option<LinkedBrush>> value)
        => value.Settable ? new Brush(value.Focused(
            active => active.Map(brush => (PlotPlane)new PlotPlane.Track(brush.Channel.Along,
                plane.Ruler(brush.Channel.Along).WithDomain(brush.Range).IfNone(() => new Axis.Linear(brush.Range)))),
            (active, edit) => (from brush in active
                               from axis in edit.Dimension(brush.Channel.Along)
                               select (Option<LinkedBrush>)(brush with { Range = axis.Domain })).ToFin(Fault.Of(SkiaReason.Missing, Channel.Id)))).Drawn(plane)
            : new View.Mark(Channel.Along.Map(horizontal: new Figure.Region { First = Range }, vertical: new Figure.Region { Second = Range })) {
                Inspect = false,
                Style = new(StyleRole.Selection),
            };
}

public sealed record SeriesTable(Key Key, string Label, Option<string> Unit, SeriesSummary Summary, Seq<TabularDatum> Rows, Option<HistogramSummary> Histogram);

public sealed record ChartTable(string Title, PlotPlane Plane, Seq<SeriesTable> Series, Option<PlotProbe> ActiveProbe);

public sealed record ColorAxis(Axis Axis, ColorRamp Ramp) {
    public Option<Bound<AxisRange>> Filter { get; init; }

    internal Option<(Axis Axis, AxisRange Range)> Window => Filter.Bind(static filter => filter.Value).Map(range => (Axis, range));

    internal static bool Shows(Option<(Axis Axis, AxisRange Range)> filter, Option<double> value)
        => filter.ForAll(window => value.ForAll(held => window.Axis.Contains(window.Range, (float)held)));

    internal static DataSeries Series(Option<ColorAxis> color, uint ordinal, Option<ColorValue> fixedColor, Option<double> value)
        => new(ordinal) { Color = fixedColor, Value = value.Map(held => color.Map(axis => (double)axis.Axis.Fraction((float)held)).IfNone(held)) };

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
                    Figure.Curve { Fill.IsSome: true } or Figure.Path { Closed: true } or Figure.Region or Figure.Bars or Figure.Box or Figure.Field => s_area,
                    Figure.Path or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Label => s_line,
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
                        new Bound<Selection>(new Key.Path(keys), context.Format.Culture.TextInfo.Listed(Series.Map(static held => held.Label)), visible, edited) {
                            Settable = true,
                        }) { Toggles = true }),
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
        Grips<PlotPlane> ends = Grips.Fixed(brush.Dimensions.Bind(held => AxisRange.Ends.Map(end => End(plane, held.Along, end))));
        return new Part.Drag<PlotPlane>(Value, ends with {
            Placed = (current, at, nearest, modifiers) => (
                from bands in Some(current.Dimensions.Choose(held => plane.Ruler(held.Along).Bands.Map(axis => (held.Along, Axis: axis))).Strict())
                where !bands.IsEmpty && !modifiers.HasFlag(KeyModifiers.Shift)
                from banded in bands.FoldM(current, (held, band) => band.Axis.BandAt(band.Along.Of(at)).Bind(range => held.WithDomain(band.Along, range))).As()
                select (Value: banded, Key: (Key)new Key.Ordinal(1u))) || ends.Placed(current, at, nearest, modifiers),
        }) { Ground = CursorShape.Crosshair }.Drawn(plane, new View.Mark(new Figure.Region {
            First = brush.Dimension(PhysicalAxis.Horizontal).Map(static axis => axis.Domain),
            Second = brush.Dimension(PhysicalAxis.Vertical).Map(static axis => axis.Domain),
        }) { Style = new(StyleRole.Selection) }).Grown();
    }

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
    private static readonly FastConcurrentLru<LayoutKey, Fin<(PlotPlane Plane, Seq<Series> Arranged)>> s_layoutCache = new(capacity: 128);
    private static readonly Messages s_messages = Messages.Of(typeof(Chart).Assembly);
    private static readonly Grips<Vector2> s_scrubGrip = Grips.Fixed([Lens.identity<Vector2>()]);

    public Option<string> Title { get; init; }
    public Option<PlotPlane> Plane { get; init; }
    public Look PlotStyle { get; init; } = new(StyleRole.Well);
    public Func<Reach, Fin<Axis>> X { get; init; } = s_fitted;
    public Func<Reach, Fin<Axis>> Y { get; init; } = s_fitted;
    public Option<Seq<Guide>> Guides { get; init; }
    public Seq<Guide> AdditionalGuides { get; init; }
    public Stacking Stacking { get; init; } = Stacking.Overlap;
    public HiddenSeriesPolicy HiddenSeries { get; init; } = HiddenSeriesPolicy.Collapse;
    public Option<ColorAxis> Color { get; init; }
    public bool ShowLegend { get; init; } = true;
    public UnitPoint LegendAlign { get; init; } = UnitPoint.TopTrailing;
    public Seq<Pinned> Backgrounds { get; init; }
    public Seq<Pinned> References { get; init; }
    public Seq<Pinned> Annotations { get; init; }
    public Option<Brush> Brush { get; init; }
    public Option<PlotChannel> Channel { get; init; }
    public Option<Bound<Option<PlotProbe>>> LinkedProbe { get; init; }
    public Option<Bound<Option<LinkedBrush>>> LinkedRange { get; init; }
    public Option<Bound<Vector2>> Scrub { get; init; }
    public Option<Part> Interaction { get; init; }
    public Option<Bound<PlotPlane>> Navigation { get; init; }
    public Option<Func<Option<Vector2>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<Option<Nearest>, IO<Unit>>> Pointed { get; init; }
    public Option<Func<PlotPlane, Nearest, View>> Probe { get; init; }
    public Option<Func<PlotPlane, PlotProbe, View>> Readout { get; init; }
    public Option<Selection> Shown { get; init; }
    public Option<Func<Edit<Selection>, IO<Unit>>> Toggled { get; init; }
    public Selection Selection { get; init; } = Selection.Unselected;
    public Option<Func<Edit<Selection>, IO<Unit>>> Selected { get; init; }

    public new Fin<PlotPlane> Fitted => Laid(Swatches.Visible).Map(static laid => laid.Plane);

    public Fin<ChartTable> Tabular(QuantityFormat format) {
        Selection visible = Swatches.Visible;
        Option<(Axis Axis, AxisRange Range)> filter = ColorFilter;
        return from laid in Laid(visible)
               let plane = Viewport(laid.Plane, Navigator)
               let rows = from held in laid.Arranged
                          where Shows(held, visible, filter)
                          let layer = held.Plane.IfNone(plane)
                          select new SeriesTable(held.Key, held.Label, held.Unit || layer.Dimension(PhysicalAxis.Vertical).Bind(static axis => axis.Unit),
                              held.Figure.Summarize(held.Label, layer, format),
                              held.Figure.Tabular(layer, format).Map(row => row with { Key = held.Keys.At(row.Index) }).Strict(), held.HistogramInfo)
               select new ChartTable(Caption(format), plane, rows.Strict(), ActiveProbe(plane, laid.Arranged));
    }

    private Legend.Swatches Swatches => new(Series) { Shown = Shown, Toggled = Toggled };

    private Option<Part.Navigate> Navigator
        => Interaction.Bind(static part => part is Part.Navigate navigable ? Some(navigable) : None) || Navigation.Map(static bound => new Part.Navigate(bound));

    private static PlotPlane Viewport(PlotPlane fitted, Option<Part.Navigate> navigation) => navigation.Bind(static held => held.Plane.Value).IfNone(fitted);

    private string Caption(QuantityFormat format) => Title.IfNone(() => format.Culture.TextInfo.Listed(Series.Map(static held => held.Label)));

    private sealed record LayoutKey(Seq<Series> Series, Option<PlotPlane> Plane, Stacking Stacking,
        Option<Selection> Visible, Option<(Axis Axis, AxisRange Range)> Filter, Func<Reach, Fin<Axis>> X, Func<Reach, Fin<Axis>> Y);

    private Option<(Axis Axis, AxisRange Range)> ColorFilter => Color.Bind(static axis => axis.Window);

    private Fin<(PlotPlane Plane, Seq<Series> Arranged)> Laid(Selection visible)
        => s_layoutCache.GetOrAdd(new LayoutKey(Series, Plane, Stacking, HiddenSeries.ReservesLayout ? None : Some(visible),
            HiddenSeries.ReservesLayout ? None : ColorFilter, X, Y), static key => {
                Seq<Series> primary = key.Series.Filter(static held => held.Plane.IsNone).Strict();
                Seq<Series> active = primary.Filter(held => Shows(held, key.Visible, key.Filter)).Strict();
                Fin<PlotPlane> Given(Func<Fin<PlotPlane>> fit) => key.Plane.Match(Some: static plane => plane, None: fit);
                return from horizontal in Given(() => key.X(Reached(active, PhysicalAxis.Horizontal))
                           .Map(static axis => (PlotPlane)new PlotPlane.Track(PhysicalAxis.Horizontal, axis)))
                       from arranged in key.Stacking.Arranged(active, horizontal)
                       from plane in Given(() => key.Y(Reached(arranged, PhysicalAxis.Vertical))
                           .Map(axis => (PlotPlane)new PlotPlane.Cartesian(horizontal.Ruler(PhysicalAxis.Horizontal), axis)))
                       let updated = toHashMap(arranged.Map(static held => (held.Key, held)))
                       select (Plane: plane, Arranged: key.Series.Map(held => held.Plane.IsNone ? updated.Find(held.Key).IfNone(held) : held).Strict());
            });

    private static Reach Reached(Seq<Series> series, PhysicalAxis along)
        => series.Fold(Reach.Empty, (reach, held) => reach.Joined(held.Figure.Reached(along)));

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Legend.Swatches swatches = Swatches;
        return Laid(swatches.Visible).Map(laid => Charted(laid.Plane, laid.Arranged, swatches, context)).IfFail(Refused);
    }

    internal static View Refused(Error error) => new Text(error.Message) { Role = TypeRole.Note, Style = Look.None with { States = [StyleState.Refused] } };

    private View Charted(PlotPlane fitted, Seq<Series> arranged, Legend.Swatches swatches, Context context) {
        Option<Part.Navigate> navigation = Navigator;
        PlotPlane plane = Viewport(fitted, navigation);
        Selection visible = swatches.Visible;
        string title = Caption(context.Format);
        Option<(Axis Axis, AxisRange Range)> filter = ColorFilter;
        Seq<(Series Series, int Ordinal, bool Shown)> entries = arranged.Map((held, ordinal) => (held, ordinal, Shows(held, visible, filter))).Strict();
        Seq<Series> visibleSeries = entries.Filter(static entry => entry.Shown).Map(static entry => entry.Series);
        Seq<Key> keys = visibleSeries.Map(static held => held.Key).Strict();
        Seq<Pinned> marks = entries.Filter(entry => entry.Shown || HiddenSeries.DrawsMuted)
            .Map(entry => Layered(entry.Series, new Pinned(entry.Series.Plane.IfNone(plane).Center, Marked(entry.Series, entry.Ordinal, entry.Shown)))).Strict();
        Option<View> linkedBrushView = Brush.Map(brush => brush.Drawn(plane))
            || (from bound in LinkedRange
                from range in bound.Value.Bind(identity)
                where range.Compatible(plane, Channel)
                select range.Drawn(plane, bound));
        Option<PlotProbe> activeProbe = ActiveProbe(plane, arranged);
        Option<View> linkedProbeOverlay = activeProbe.Map(probe => Readout.Match(
            Some: render => render(plane, probe),
            None: () => CrosshairView(plane, probe.Data, [probe.Sample.Match(
                Some: sample => arranged.Find(held => held.Key == sample.Series).Match(
                    Some: held => (held.Label, held.Figure.Spoken(held.Plane.IfNone(plane), (sample.SampleIndex, sample.Data), context.Format)),
                    None: () => (sample.Series.Identifier, plane.Spoken(sample.Data, context.Format))),
                None: () => (title, plane.Spoken(probe.Data, context.Format)))])));
        Seq<Pinned> interior = Backgrounds
            + References
            + Annotations
            + Selected.Map(selected => Seq(new Pinned(plane.Center, new Plotted(plane, marks) {
                Behavior = Behavior.None with {
                    Part = new Part.Choose(keys, new Bound<Selection>(new Key.Path(keys), title, Selection, selected) { Settable = true }),
                },
            }.Grown()))).IfNone(marks)
            + visibleSeries.Choose(held => held.LabelAt.Map(at => Layered(held, new Pinned(at, new Text(held.Label) { Role = TypeRole.Label }) { Align = UnitPoint.Center })))
            + linkedBrushView.Map(view => new Pinned(plane.Center, view)).ToSeq()
            + linkedProbeOverlay.Map(view => new Pinned(plane.Center, view)).ToSeq();
        Seq<Guide> guides = Guides.IfNone(() => plane.Dimensions.Map(static held => new Guide(held.Along))) + AdditionalGuides;
        Option<Part.Drag> drag = Interaction.Bind(static part => part is Part.Drag held ? Some(held) : None)
            || Scrub.Map<Part.Drag>(scrub => new Part.Drag<Vector2>(scrub, s_scrubGrip) { Ground = CursorShape.Crosshair });
        Option<Func<Option<Nearest>, IO<Unit>>> linkedWrite = LinkedProbe.Filter(static bound => bound.Settable)
            .Map<Func<Option<Nearest>, IO<Unit>>>(bound => nearest => bound.Write(EditPhase.Preview, nearest.Bind(near => ProbeOf(plane, arranged, near))));
        Option<Func<Option<Nearest>, IO<Unit>>> pointed = (from report in Pointed
                                                           from write in linkedWrite
                                                           select (Func<Option<Nearest>, IO<Unit>>)(nearest => report(nearest).Bind(_ => write(nearest))))
            || Pointed
            || linkedWrite;
        View plot = new Plotted(plane, drag.Map(held => Seq(new Pinned(plane.Center, held.Drawn(plane, new Plotted(plane, interior).Grown()).Grown())))
            .IfNone(interior)) {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Style = PlotStyle with { Rules = ColorAxis.Sheet(Color).Combine(PlotStyle.Rules) },
            Behavior = Behavior.None with {
                Part = drag.IsSome ? None : Interaction.Filter(static part => part is not Part.Navigate) || navigation.Map<Part>(navigable => navigable with {
                    Plane = navigable.Plane with { Value = Some(plane), Default = navigable.Plane.Default || Some(fitted) },
                }),
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Image,
                Label = title,
                Chart = Described(plane, visibleSeries, guides, title, activeProbe, context.Format),
            },
            Guides = guides,
            Hovered = Hovered,
            Pointed = pointed,
            Crosshair = Probe.Map<Func<Nearest, View>>(probe => nearest => probe(plane, nearest))
                || Readout.Map<Func<Nearest, View>>(render => nearest => ProbeOf(plane, arranged, nearest).Map(probe => render(plane, probe)).IfNone(static () => new Layers()))
                || Some<Func<Nearest, View>>(nearest => {
                    Seq<(Series Series, (int Index, Vector2 Value) Datum)> read = Readings(arranged, nearest);
                    return read.Head.Map(first => CrosshairView(
                        plane,
                        Positioned(plane, first.Series, first.Datum.Value, nearest.Position),
                        read.Map(held => (held.Series.Label, held.Series.Figure.Spoken(held.Series.Plane.IfNone(plane), held.Datum, context.Format))).Strict()))
                        .IfNone(static () => new Layers());
                }),
        };
        return Legend.Of(Color, Some(swatches).Filter(_ => Series.Count > 1 || Toggled.IsSome)).Filter(_ => ShowLegend)
            .Map(legend => (View)new Layers(plot, new Flex(PhysicalAxis.Vertical, legend) { Align = LegendAlign }.Grown()))
            .IfNone(plot);

        Pinned Layered(Series series, Pinned held) => series.Plane.Map(alternate => new Pinned(plane.Center, new Plotted(alternate, held).Grown())).IfNone(held);
    }

    private Option<PlotProbe> ActiveProbe(PlotPlane plane, Seq<Series> arranged)
        => LinkedProbe.Bind(static bound => bound.Value).Bind(identity).Bind(probe => (
                from sample in probe.Sample
                from key in sample.Key
                from series in arranged.Find(held => held.Key == sample.Series)
                where probe.Channel.Match(Some: channel => channel.Compatible(plane, Channel), None: () => Channel.IsNone)
                from index in series.Keys.Position(key)
                from datum in series.Figure.Data.Find(held => held.Index == index)
                select new PlotProbe(Positioned(plane, series, datum.Value, None), Channel || series.Channel, sample with { SampleIndex = index, Data = datum.Value }))
                || Some(probe).Filter(held => held.Compatible(plane, Channel)))
            || Scrub.Bind(static scrub => scrub.Value).Filter(Figure.Placeable).Map(at => new PlotProbe(plane.Constrained(at), Channel));

    private Option<PlotProbe> ProbeOf(PlotPlane plane, Seq<Series> arranged, Nearest nearest) {
        Option<(Series Series, (int Index, Vector2 Value) Datum)> reading = Readings(arranged, nearest).Head;
        return (reading.Map(held => Positioned(plane, held.Series, held.Datum.Value, nearest.Position)) || nearest.Position)
            .Map(at => new PlotProbe(at, Channel || reading.Bind(static held => held.Series.Channel) || nearest.Channel,
                reading.Map(static held => new SampleIdentity(held.Series.Key, held.Datum.Index, held.Datum.Value) { Key = held.Series.Keys.At(held.Datum.Index) })));
    }

    private static bool Shows(Series series, Option<Selection> visible, Option<(Axis Axis, AxisRange Range)> filter)
        => visible.ForAll(selection => selection.Holds(series.Key)) && ColorAxis.Shows(filter, series.Value);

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

    private static Seq<(Series Series, (int Index, Vector2 Value) Datum)> Readings(Seq<Series> arranged, Nearest nearest)
        => arranged.Choose(held => nearest.Data.Find(held.Key).Map(datum => (Series: held, Datum: datum))).Strict();

    private static Vector2 Positioned(PlotPlane plane, Series series, Vector2 at, Option<Vector2> pointer)
        => series.Plane.Fold(at, (_, alternate) => pointer.Filter(_ => alternate.Aspect != plane.Aspect)
            .IfNone(() => plane.Value(alternate.ProjectedUnit(at))));

    private static View CrosshairView(PlotPlane plane, Vector2 raw, Seq<(string Label, string Value)> rows) {
        Vector2 at = plane.Constrained(raw);
        Seq<Pinned> lines = from dimension in plane.Dimensions
                            where plane is PlotPlane.Track or PlotPlane.Polar || dimension.Along == PhysicalAxis.Horizontal
                            let grid = new Figure.Grid(dimension.Along) { Ticks = Seq((Value: dimension.Along.Of(at), Major: true)) }
                            select new Pinned(plane.Center, new Mark(grid) { Inspect = false, Style = new(StyleRole.Crosshair) });
        View readout = new Flex(PhysicalAxis.Vertical, rows.Map(static row => (View)new Flex(PhysicalAxis.Horizontal,
            new Text(row.Label) { Role = TypeRole.Label },
            new Text(row.Value) { Role = TypeRole.Value }) { Baseline = Baseline.Cap })) {
            Style = new(StyleRole.Readout),
        };
        return new Layers(
            new Plotted(plane, lines).Grown(),
            new Flex(PhysicalAxis.Vertical, readout) { Align = plane.ReadoutAlign(at) }.Grown()).Grown();
    }

    private static ChartDescription Described(PlotPlane plane, Seq<Series> arranged, Seq<Guide> guides, string title, Option<PlotProbe> activeProbe, QuantityFormat format) {
        Seq<AxisDescription> axes = plane.Dimensions.Map(held => new AxisDescription(
            guides.Filter(guide => guide.Along == held.Along && guide.Axis.IsNone).Choose(static guide => guide.Title).Head || held.Axis.Name,
            held.Axis) { Along = held.Along })
            + guides.Choose(static guide => guide.Axis.Map(axis => new AxisDescription(guide.Title || axis.Name, axis) { Along = guide.Along }));
        Seq<string> notes = arranged.Map(held => format.Culture.TextInfo.Listed(
                Seq(held.Figure.Describe(held.Label, held.Plane.IfNone(plane), format).Description) + held.HistogramInfo.Map(Outside).IfNone([])))
            + activeProbe.Map(probe => s_messages.Write(format.Culture, "Chart.Probe", ("position", plane.Spoken(probe.Data, format)))).ToSeq();
        return new(title, axes, arranged.Map(static held => new SeriesDescription(held.Label, held.Figure))) {
            Summary = notes.IsEmpty ? None : string.Join("; ", notes),
        };

        Seq<string> Outside(HistogramSummary histogram)
            => histogram.State.Map<Option<string>>(missing: "Chart.Missing", empty: "Chart.Empty", populated: None).Map(key => s_messages.Write(format.Culture, key)).ToSeq()
                + Seq<(string Key, int Count)>(("Chart.Underflow", histogram.Underflow.Count), ("Chart.Overflow", histogram.Overflow.Count), ("Chart.Invalid", histogram.Invalid.Count))
                    .Filter(static held => held.Count > 0).Map(held => s_messages.Write(format.Culture, held.Key, ("count", held.Count)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Charts {
    public static View Histogram(params Seq<(string Label, Seq<double> Values)> series) => Overlaid(series, static (label, samples) => Series.Histogram(new Key.Named(label), label, samples));

    public static View Line(params Seq<(string Label, Seq<double> Values)> series) => Overlaid(series, static (label, samples) => new Series(label, new Figure.Curve(samples)));

    private static View Overlaid(Seq<(string Label, Seq<double> Values)> series, Func<string, Samples, Fin<Series>> plotted)
        => series.Traverse(held => plotted(held.Label, Samples.Immutable([.. held.Values.Map(static value => (float)value)])))
            .As().Match(Succ: static made => new Chart(made), Fail: Chart.Refused);
}
