using System.Numerics;
using System.Numerics.Tensors;
using BitFaster.Caching.Lru;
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

public sealed record SampleIdentity(Key Series, int SampleIndex, Vector2 Data);

public sealed record PlotProbe(Vector2 Data, Option<PlotChannel> Channel = default, Option<SampleIdentity> Sample = default) {
    public bool Compatible(PlotPlane plane, Option<PlotChannel> targetChannel)
        => Figure.Placeable(Data)
            && Channel.Match(
                Some: channel => targetChannel.Match(
                    Some: channel.Compatible,
                    None: () => plane.Dimension(channel.Along).Exists(axis => channel.Unit.ForAll(unit =>
                        axis.Unit.Exists(axisUnit => string.Equals(unit, axisUnit, StringComparison.OrdinalIgnoreCase))))),
                None: () => targetChannel.IsNone && plane.Dimensions.Exists(held => held.Axis.Domain.Contains(held.Along.Of(Data))));
}

public sealed record LinkedBrush(AxisRange Range, PlotChannel Channel) {
    public bool Compatible(PlotPlane plane, Option<PlotChannel> targetChannel)
        => targetChannel.Match(
            Some: Channel.Compatible,
            None: () => plane.Dimension(Channel.Along).Exists(axis => Channel.Unit.ForAll(unit =>
                axis.Unit.Exists(axisUnit => string.Equals(unit, axisUnit, StringComparison.OrdinalIgnoreCase)))));
}

public sealed record SeriesTable(Key Key, string Label, Option<string> Unit, SeriesSummary Summary, Seq<TabularDatum> Rows, Option<HistogramSummary> Histogram);

public sealed record ChartTable(string Title, PlotPlane Plane, Seq<SeriesTable> Series, Option<PlotProbe> ActiveProbe);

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
    private static readonly FastConcurrentLru<LayoutCacheKey, Fin<(PlotPlane Plane, Seq<Series> Arranged)>> s_layoutCache = new(capacity: 128);
    private static readonly Grips<Vector2> s_scrubGrip = Grips.Fixed([Lens.identity<Vector2>()]);

    public Option<string> Title { get; init; }
    public Option<PlotPlane> Plane { get; init; }
    public Look PlotStyle { get; init; } = new(StyleRole.Well);
    public Func<Reach, Fin<Axis>> X { get; init; } = s_fitted;
    public Func<Reach, Fin<Axis>> Y { get; init; } = s_fitted;
    public Option<Axis> SecondaryX { get; init; }
    public Option<Axis> SecondaryY { get; init; }
    public Option<Guide> SecondaryXGuide { get; init; }
    public Option<Guide> SecondaryYGuide { get; init; }
    public Option<Seq<Guide>> Guides { get; init; }
    public Stacking Stacking { get; init; } = Stacking.Overlap;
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
        return Laid(visible).Map(laid => {
            string title = Title.IfNone(() => format.Culture.TextInfo.Listed(Series.Map(static held => held.Label)));
            PlotPlane plane = (Interaction.Bind(static part => part is Part.Navigate navigable ? Some(navigable) : None)
                || Navigation.Map(static bound => new Part.Navigate(bound)))
                .Bind(static navigable => navigable.Plane.Value).IfNone(laid.Plane);
            Option<PlotProbe> activeProbe = ActiveProbe(plane);
            return new ChartTable(
                title,
                plane,
                laid.Arranged.Filter(held => Shows(held, visible)).Map(held => {
                    PlotPlane layerPlane = held.Plane.IfNone(plane);
                    return new SeriesTable(
                        held.Key,
                        held.Label,
                        held.Unit || layerPlane.Unit(PhysicalAxis.Vertical),
                        held.Figure.Summarize(held.Label, layerPlane, format),
                        held.Figure.Tabular(layerPlane, format),
                        held.HistogramInfo);
                }).Strict(),
                activeProbe);
        });
    }

    private Legend.Swatches Swatches => new(Series) { Shown = Shown, Toggled = Toggled };

    private Fin<(PlotPlane Plane, Seq<Series> Arranged)> Laid(Selection visible)
        => s_layoutCache.GetOrAdd(new LayoutCacheKey(Series, Plane, Stacking, visible, X, Y), static key => {
            Seq<Series> primary = key.Series.Filter(static held => held.Plane.IsNone).Strict();
            return key.Plane.Map(plane => key.Stacking.Arranged(primary, plane).Map(arranged => (Plane: plane, Arranged: Merged(key.Series, arranged)))).IfNone(() =>
                from x in key.X(Reached(primary, PhysicalAxis.Horizontal, key.Visible))
                from arranged in key.Stacking.Arranged(primary, new PlotPlane.Track(PhysicalAxis.Horizontal, x))
                from y in key.Y(Reached(arranged, PhysicalAxis.Vertical, key.Visible))
                select (Plane: (PlotPlane)new PlotPlane.Cartesian(x, y), Arranged: Merged(key.Series, arranged)));
        });

    private static Seq<Series> Merged(Seq<Series> original, Seq<Series> arrangedPrimary) {
        HashMap<Key, Series> updated = toHashMap(arrangedPrimary.Map(static held => (held.Key, held)));
        return original.Map(held => held.Plane.IsNone ? updated.Find(held.Key).IfNone(held) : held).Strict();
    }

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
        string title = Title.IfNone(() => context.Format.Culture.TextInfo.Listed(Series.Map(static held => held.Label)));
        Seq<Series> visibleSeries = arranged.Filter(held => Shows(held, visible)).Strict();
        Seq<Key> keys = visibleSeries.Map(static held => held.Key).Strict();
        Seq<Pinned> marks = arranged.Map((held, ordinal) => {
            Mark mark = Marked(held, ordinal, Shows(held, visible));
            return held.Plane.Match(
                Some: layerPlane => new Pinned(plane.Center, new Plotted(layerPlane, new Pinned(layerPlane.Center, mark)).Grown()),
                None: () => new Pinned(plane.Center, mark));
        }).Strict();
        Option<LinkedBrush> activeRange = LinkedRange.Bind(static held => held.Value).Bind(identity).Filter(range => range.Compatible(plane, Channel));
        Option<View> linkedBrushView = Brush.Map(brush => brush.Drawn(plane))
            || activeRange.Map(range => {
                Figure.Region region = range.Channel.Along.Switch(
                    range.Range,
                    horizontal: static span => new Figure.Region { First = span },
                    vertical: static span => new Figure.Region { Second = span });
                return LinkedRange.Filter(static bound => bound.Settable).Match<View>(
                    Some: bound => {
                        PlotPlane track = new PlotPlane.Track(range.Channel.Along, plane.Ruler(range.Channel.Along).WithDomain(range.Range).IfNone(() => new Axis.Linear(range.Range)));
                        Bound<PlotPlane> adapted = new(bound.Key, bound.Name, track, edit => edit.From(track)
                            .ToOption()
                            .Bind(next => next.Dimension(range.Channel.Along))
                            .Map(axis => bound.Write(edit.Phase, range with { Range = axis.Domain }))
                            .IfNone(unitIO));
                        return new Brush(adapted).Drawn(plane);
                    },
                    None: () => new Mark(region) { Inspect = false, Style = new(StyleRole.Selection) });
            });
        Option<PlotProbe> activeProbe = ActiveProbe(plane);
        Option<View> linkedProbeOverlay = activeProbe.Map(probe => Readout.Match(
            Some: render => render(plane, probe),
            None: () => CrosshairView(plane, probe.Data,
                probe.Sample.Map(sample => Seq((Label: arranged.Find(held => held.Key == sample.Series).Map(static held => held.Label).IfNone(sample.Series.Identifier),
                    Value: arranged.Find(held => held.Key == sample.Series)
                        .Map(held => held.Figure.Spoken(held.Plane.IfNone(plane), (sample.SampleIndex, sample.Data), context.Format))
                        .IfNone(() => plane.Spoken(sample.Data, context.Format)))))
                    .IfNone(() => Seq((Label: title, Value: plane.Spoken(probe.Data, context.Format)))))));
        Seq<Pinned> interior = Backgrounds
            + References
            + Annotations
            + Selected.Map(selected => Seq(new Pinned(plane.Center, new Plotted(plane, marks) {
                Behavior = Behavior.None with { Part = new Part.Choose(keys, new Bound<Selection>(new Key.Path(keys), title, Selection, selected)) },
            }.Grown()))).IfNone(marks)
            + arranged.Choose(static held => held.LabelAt.Map(at => new Pinned(at, new Text(held.Label) { Role = TypeRole.Label }) { Align = UnitPoint.Center }))
            + linkedBrushView.Map(view => new Pinned(plane.Center, view)).ToSeq()
            + linkedProbeOverlay.Map(view => new Pinned(plane.Center, view)).ToSeq();
        Seq<Guide> primaryGuides = Guides.IfNone(() => plane.Dimensions.Map(static held => new Guide(held.Along)));
        Seq<Guide> guides = primaryGuides
            + SecondaryX.Map(axis => SecondaryXGuide.IfNone(static () => new Guide(PhysicalAxis.Horizontal) { Edge = Fraction.MaxValue, Grid = false }) with { Axis = axis }).ToSeq()
            + SecondaryY.Map(axis => SecondaryYGuide.IfNone(static () => new Guide(PhysicalAxis.Vertical) { Edge = Fraction.MaxValue, Grid = false }) with { Axis = axis }).ToSeq();
        Option<Part.Drag> drag = Interaction.Bind(static part => part is Part.Drag held ? Some(held) : None)
            || Scrub.Map<Part.Drag>(scrub => new Part.Drag<Vector2>(scrub, s_scrubGrip) { Ground = CursorShape.Crosshair });
        Option<Func<Option<Nearest>, IO<Unit>>> linkedWrite = LinkedProbe.Filter(static bound => bound.Settable)
            .Map<Func<Option<Nearest>, IO<Unit>>>(bound => nearest => bound.Write(EditPhase.Preview, nearest.Bind(near => ProbeOf(arranged, near))));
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
                || Readout.Map<Func<Nearest, View>>(render => nearest => ProbeOf(arranged, nearest).Map(probe => render(plane, probe)).IfNone(static () => new Layers()))
                || Some<Func<Nearest, View>>(nearest => Crossed(plane, arranged, nearest, context.Format)),
        };
        return Legend.Of(Color, Some(swatches).Filter(_ => Series.Count > 1 || Toggled.IsSome)).Filter(_ => ShowLegend)
            .Map(legend => (View)new Layers(plot, new Flex(PhysicalAxis.Vertical, legend) { Align = LegendAlign }.Grown()))
            .IfNone(plot);
    }

    private Option<PlotProbe> ActiveProbe(PlotPlane plane)
        => LinkedProbe.Bind(static bound => bound.Value).Bind(identity).Filter(probe => probe.Compatible(plane, Channel))
            || Scrub.Bind(static scrub => scrub.Value).Filter(Figure.Placeable).Map(at => new PlotProbe(plane.Constrained(at), Channel));

    private Option<PlotProbe> ProbeOf(Seq<Series> arranged, Nearest nearest) {
        Option<SampleIdentity> sample = arranged.Choose(held => nearest.Data.Find(held.Key).Map(datum => new SampleIdentity(held.Key, datum.Index, datum.Value))).Head;
        return (sample.Map(static held => held.Data) || nearest.Position).Map(at => new PlotProbe(at, Channel || nearest.Channel, sample));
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
        return read.Head.Map<View>(first => CrosshairView(
            plane,
            first.Datum.Value,
            read.Map(held => (held.Series.Label, held.Series.Figure.Spoken(held.Series.Plane.IfNone(plane), held.Datum, format))).Strict()))
            .IfNone(static () => new Layers());
    }

    internal static View CrosshairView(PlotPlane plane, Vector2 raw, Seq<(string Label, string Value)> rows) {
        Vector2 at = plane.Constrained(raw);
        Seq<Pinned> lines = plane switch {
            PlotPlane.Track track => [
                new Pinned(plane.Center, new Mark(new Figure.Grid(track.Along) { Ticks = Seq((Value: track.Along.Of(at), Major: true)) }) {
                    Inspect = false,
                    Style = new(StyleRole.Crosshair),
                }),
            ],
            PlotPlane.Polar polar => Seq(
                new Pinned(plane.Center, new Mark(new Figure.Grid(PhysicalAxis.Horizontal) { Ticks = Seq((Value: at.X, Major: true)) }) {
                    Inspect = false,
                    Style = new(StyleRole.Crosshair),
                }))
                + polar.Radius.Map(_ => new Pinned(plane.Center, new Mark(new Figure.Grid(PhysicalAxis.Vertical) { Ticks = Seq((Value: at.Y, Major: true)) }) {
                    Inspect = false,
                    Style = new(StyleRole.Crosshair),
                })).ToSeq(),
            PlotPlane.Cartesian or PlotPlane.Mapped => [
                new Pinned(plane.Center, new Mark(new Figure.Grid(PhysicalAxis.Horizontal) { Ticks = Seq((Value: at.X, Major: true)) }) {
                    Inspect = false,
                    Style = new(StyleRole.Crosshair),
                }),
            ],
        };
        View readout = new Flex(PhysicalAxis.Vertical, rows.Map(static row => (View)new Flex(PhysicalAxis.Horizontal,
            new Text(row.Label) { Role = TypeRole.Label },
            new Text(row.Value) { Role = TypeRole.Value }) { Baseline = Baseline.Cap })) {
            Style = new(StyleRole.Readout),
        };
        return new Layers(
            new Plotted(plane, lines).Grown(),
            new Flex(PhysicalAxis.Vertical, readout) { Align = plane.ReadoutAlign(at) }.Grown()).Grown();
    }

    private ChartDescription Described(PlotPlane plane, Seq<Series> arranged, Seq<Guide> guides, string title, Option<PlotProbe> activeProbe, QuantityFormat format) {
        Seq<AxisDescription> axes = plane.Dimensions.Map(held => new AxisDescription(
            guides.Filter(guide => guide.Along == held.Along && guide.Axis.IsNone).Choose(static guide => guide.Title).Head || held.Axis.Name,
            held.Axis) { Along = held.Along })
            + SecondaryX.Map(axis => new AxisDescription(SecondaryXGuide.Bind(static guide => guide.Title) || axis.Name, axis) { Along = PhysicalAxis.Horizontal }).ToSeq()
            + SecondaryY.Map(axis => new AxisDescription(SecondaryYGuide.Bind(static guide => guide.Title) || axis.Name, axis) { Along = PhysicalAxis.Vertical }).ToSeq();
        Seq<string> seriesNotes = arranged.Map(held => {
            string summary = held.Figure.Summarize(held.Label, held.Plane.IfNone(plane), format).Description;
            return held.HistogramInfo.Map(info => info.State.Switch(
                (Summary: summary, Info: info, Culture: format.Culture),
                missing: static state => $"{state.Summary} (missing data)",
                empty: static state => string.Create(
                    state.Culture,
                    $"{state.Summary} (empty: {state.Info.UnderflowCount} underflow, {state.Info.OverflowCount} overflow, {state.Info.InvalidCount} invalid)"),
                populated: static state => state.Info.UnderflowCount > 0 || state.Info.OverflowCount > 0 || state.Info.InvalidCount > 0
                    ? string.Create(state.Culture, $"{state.Summary} ({state.Info.UnderflowCount} underflow, {state.Info.OverflowCount} overflow, {state.Info.InvalidCount} invalid)")
                    : state.Summary)).IfNone(summary);
        }).Strict();
        Option<string> probeNote = activeProbe.Map(probe => $"Probe at {plane.Spoken(probe.Data, format)}");
        Seq<string> notes = seriesNotes + probeNote.ToSeq();
        return new(title, axes, arranged.Map(static held => new SeriesDescription(held.Label, held.Figure))) {
            Summary = notes.IsEmpty ? None : string.Join("; ", notes),
        };
    }
}

file sealed record LayoutCacheKey(
    Seq<Series> Series,
    Option<PlotPlane> Plane,
    Stacking Stacking,
    Selection Visible,
    Func<Reach, Fin<Axis>> X,
    Func<Reach, Fin<Axis>> Y);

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
