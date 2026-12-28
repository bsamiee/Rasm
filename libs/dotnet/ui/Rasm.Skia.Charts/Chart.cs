using System.Numerics;
using BitFaster.Caching.Lru;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class HiddenPolicy {
    public static readonly HiddenPolicy Collapse = new(reservesLayout: false, drawsMuted: false);
    public static readonly HiddenPolicy Reserve = new(reservesLayout: true, drawsMuted: false);
    public static readonly HiddenPolicy Mute = new(reservesLayout: true, drawsMuted: true);

    public bool ReservesLayout { get; }
    public bool DrawsMuted { get; }
}

[SmartEnum]
public sealed partial class Stacking {
    private sealed record Layer(AxisRange Domain, Samples Values, Func<Samples, Samples, Figure> Rebuilt);

    public static readonly Stacking Overlap = new(static (series, _) => series);
    public static readonly Stacking Stacked = new(static (series, _) => Summed(series, normalized: false));
    public static readonly Stacking Normalized = new(static (series, _) => Summed(series, normalized: true));
    public static readonly Stacking Grouped = new(static (series, across) => {
        Seq<Option<Figure.Bars>> bars = series.Map(static held => held.Plotted.Bind(static figure => figure is Figure.Bars drawn ? Some(drawn) : None)).Strict();
        float widest = bars.Somes().Map(static held => (float)held.Width).Max(0f);
        return series.Map((held, index) => (Series: held, Index: index)).Traverse(held =>
            from drawn in bars[held.Index].ToFin(Fault.Of(ChartReason.Unstackable, held.Series.Name, held.Index))
            from width in Fraction.Validated((float)drawn.Width / series.Count)
            let offset = ((held.Index + 0.5f) / series.Count - 0.5f) * widest * across.Bandwidth * (float)drawn.Values.Spacing(drawn.Domain)
            from domain in AxisRange.Validated(drawn.Domain.From + offset, drawn.Domain.To + offset)
            select held.Series.Replotted(drawn with { Domain = domain, Width = width })).As();
    });

    [UseDelegateFromConstructor]
    internal partial Fin<Seq<Series>> Arranged(Seq<Series> series, Axis across);

    private static Fin<Seq<Series>> Summed(Seq<Series> series, bool normalized)
        => from layers in series.Traverse(static held => held.Plotted.Bind(static figure => figure switch {
            Figure.Curve curve => Some(new Layer(curve.Domain, curve.Samples, (lower, upper) => curve with { Samples = upper, Fill = curve.Fill.Map(_ => (Floor)new Floor.Lower(lower)) })),
            Figure.Bars bars => Some(new Layer(bars.Domain, bars.Values, (lower, upper) => bars with { Values = upper, Floor = new Floor.Lower(lower) })),
            Figure.Path or Figure.Region or Figure.Graph or Figure.Grid or Figure.Points or Figure.Box or Figure.Field or Figure.Label => None,
        }).ToFin(Fault.Of(ChartReason.Unstackable, held.Name))).As()
           from _ in Fault.Unless(layers.ForAll(layer => layer.Domain == layers[0].Domain && layer.Values.Items.Length == layers[0].Values.Items.Length), ChartReason.Uneven,
               layers.Map(static layer => (layer.Domain, layer.Values.Items.Length)))
           select series.Zip(Placed(layers, normalized), static (held, figure) => held.Replotted(figure)).Strict();

    private static Seq<Figure> Placed(Seq<Layer> layers, bool normalized) {
        double[] levels = new double[layers.Head.Map(static layer => layer.Values.Items.Length).IfNone(0)];
        double[] shares = [.. levels.Select((_, at) => normalized && layers.Sum(layer => Math.Abs(Finite(layer.Values.Items[at]))) is > 0d and var total ? total : 1d)];
        return layers.Zip(layers.Scan((Above: levels, Below: levels), static (held, layer) => (
                [.. held.Above.Zip(layer.Values.Items, static (level, value) => level + double.Max(0d, Finite(value)))],
                [.. held.Below.Zip(layer.Values.Items, static (level, value) => level + double.Min(0d, Finite(value)))])), (layer, held) => {
                    double[] lower = [.. layer.Values.Items.Select((value, at) => (value < 0f ? held.Below : held.Above)[at])];
                    return layer.Rebuilt(Samples.Immutable([.. lower.Select((level, at) => (float)(level / shares[at]))]),
                        Samples.Immutable([.. lower.Select((level, at) => (float)((level + layer.Values.Items[at]) / shares[at]))]));
                }).Strict();

        static double Finite(float value) => float.IsFinite(value) ? value : 0d;
    }
}

public readonly union ChartTool(Interaction, Brush, Measurement, ImageMark, Scrub);

public sealed record Measurement(Bound<Seq<Vector2>> Points) {
    public bool Closed { get; init; }
}

public sealed record Scrub(Bound<Vector2> At);

public sealed record SeriesPoint(Key Series, DataPoint Point) {
    public Option<Key> Key { get; init; }
}

public sealed record LinkedCursor(Vector2 At) {
    public Option<PlotChannel> Channel { get; init; }
    public Option<SeriesPoint> Point { get; init; }

    public bool Compatible(PlotPlane plane, Option<PlotChannel> target)
        => Figure.Placeable(At)
            && Channel.Match(
                Some: channel => channel.Compatible(plane, target),
                None: () => target.IsNone && plane.Dimensions.ForAll(held => held.Axis.Contains(held.Axis.Domain, held.Along.Of(At))));
}

public sealed record LinkedRange(AxisRange Range, PlotChannel Channel) {
    public bool Compatible(PlotPlane plane, Option<PlotChannel> target) => Channel.Compatible(plane, target);
}

public sealed record SeriesTable(Key Key, string Name, Option<string> Unit, SeriesSummary Summary, Seq<TabularDatum> Rows, Option<Histogram> Binned);

public sealed record ChartTable(string Title, PlotPlane Plane, Seq<SeriesTable> Series, Option<LinkedCursor> Cursor);

public sealed record Chart(params Seq<Series> Series) : View.Component {
    private sealed record Fitting(Seq<Series> Series, Option<PlotPlane> Plane, AxisFit X, AxisFit Y, Stacking Stacking, Option<HashSet<Key>> Active);

    private static readonly FastConcurrentLru<Fitting, Fin<(PlotPlane Plane, Seq<Series> Series)>> s_fitted = new(capacity: 128);

    public Option<string> Title { get; init; }
    public ElementStyle PlotStyle { get; init; } = new(StyleRole.Well);
    public Seq<Positioned> Backgrounds { get; init; }
    public Seq<Positioned> Annotations { get; init; }
    public Option<ColorAxis> Color { get; init; }
    public bool RescalesColor { get; init; }

    // --- [AXES]

    public Option<PlotPlane> Plane { get; init; }
    public AxisFit X { get; init; }
    public AxisFit Y { get; init; }
    public Option<Seq<Guide>> Guides { get; init; }
    public Stacking Stacking { get; init; } = Stacking.Overlap;

    // --- [PANELS]

    public Option<UnitPoint> Legend { get; init; } = UnitPoint.TopTrailing;
    public Option<UnitPoint> Minimap { get; init; }
    public Option<UnitPoint> Zooms { get; init; }
    public Seq<(UnitPoint At, View View)> Controls { get; init; }
    public Seq<(string Name, PlotPlane Plane)> Saved { get; init; }
    public Option<Vector2> Pointer { get; init; }

    // --- [VISIBILITY]

    public Option<Bound<Selection>> Shown { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public HashSet<Key> Hidden { get; init; }
    public HashSet<Key> Isolated { get; init; }
    public HiddenPolicy WhenHidden { get; init; } = HiddenPolicy.Collapse;
    public float Overscan { get; init; } = 0.25f;

    // --- [TOOLS]

    public Seq<ChartTool> Tools { get; init; }
    public Option<Factor> Fine { get; init; }
    public Option<PlotChannel> Channel { get; init; }
    public Option<Bound<Option<LinkedCursor>>> Cursor { get; init; }
    public Option<Bound<Option<LinkedRange>>> Range { get; init; }
    public Option<Func<PlotPlane, Nearest, View>> Readout { get; init; }
    public Option<Func<Option<Vector2>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<Option<Nearest>, IO<Unit>>> Pointed { get; init; }

    // --- [MEASURES]

    public Option<Bound<float>> Playhead { get; init; }
    public Option<SequenceDomain> Sequence { get; init; }
    public bool Ruler { get; init; }
    public Func<Vector2, Vector2, float> Distance { get; init; } = Vector2.Distance;
    public Option<Notation> DistanceNotation { get; init; }

    // --- [FITTING]

    public new Fin<PlotPlane> Fitted => Fit.Map(static fit => fit.Plane);

    internal Selection Visible => Shown.Bind(static shown => shown.Value)
        .IfNone(() => new Selection.Many(Series.Filter(static held => held.Visible).Map(static held => held.Key).Distinct().Strict()));

    internal bool Shows(Series series, Selection visible)
        => visible.Holds(series.Key) && !Hidden.Contains(series.Key) && (series.Plotted.IsNone || Isolates(series.Key)) && Colors(series.Value);

    internal bool Isolates(params Seq<Key> keys) => Isolated.IsEmpty || keys.Exists(Isolated.Contains);

    internal bool Colors(Option<double> value) => Color.ForAll(color => value.ForAll(color.Shows));

    internal string Caption(QuantityFormat format) => Title.IfNone(() => format.Culture.TextInfo.Listed(Series.Map(static held => held.Name)));

    private Fin<(PlotPlane Plane, Seq<Series> Series)> Fit {
        get {
            Selection visible = Visible;
            return s_fitted.GetOrAdd(new Fitting(Series, Plane, X, Y, Stacking,
                WhenHidden.ReservesLayout ? None : Some(toHashSet(Series.Filter(held => Shows(held, visible)).Map(static held => held.Key)))), static key => {
                    Seq<Series> active = key.Series.Filter(held => held.Plane.IsNone && held.Marks.Current.IsSome && key.Active.ForAll(keys => keys.Contains(held.Key))).Strict();
                    Option<PlotPlane> stated = key.Plane || (key.Series.ForAll(static held => held.Plane.IsSome) ? key.Series.Head.Bind(static held => held.Plane) : None);
                    Seq<string> repeated = toSeq(key.Series.GroupBy(static held => held.Key).Where(static held => held.Skip(1).Any()).Select(static held => held.First().Name)).Strict();
                    return from distinct in Fault.Unless(repeated.IsEmpty, ChartReason.Repeated, string.Join(", ", repeated))
                           from across in stated.Match<Fin<Axis>>(
                               Some: static plane => plane.Ruler(PhysicalAxis.Horizontal),
                               None: () => Measured(active, PhysicalAxis.Horizontal, key.X, static held => held.X))
                           from arranged in key.Stacking.Arranged(active, across)
                           from plane in stated.Match<Fin<PlotPlane>>(
                               Some: static plane => plane,
                               None: () => Measured(arranged, PhysicalAxis.Vertical, key.Y, static held => held.Y).Map<PlotPlane>(up => new PlotPlane.Cartesian(across, up)))
                           let placed = toHashMap(arranged.Map(static held => (held.Key, held)))
                           select (Plane: plane, Series: key.Series.Map(held => placed.Find(held.Key).IfNone(held)).Strict());
                });

            static Fin<Axis> Measured(Seq<Series> series, PhysicalAxis along, AxisFit stated, Func<Series, AxisFit> own)
                => (stated is null ? series.Map(own).Find(static fit => fit is not null).IfNone(stated) : stated)
                    .Over(series.Fold(DataExtent.Empty, (extent, held) => extent.Joined(held.Extent(along))));
        }
    }

    // --- [DRAWING]

    public override View Build(BuildContext context)
        => Fit.Match(
            Succ: fit => new ChartDrawing(this, context.Format, fit.Plane, fit.Series,
                Series.Exists(static held => held.Placement.IsSome) ? new SKSize(context.Width, context.Height) : SKSize.Empty).Build(context),
            Fail: Refused);

    internal static View Refused(Error error) => new Text(error.Message) { Role = TypeRole.Note, Style = ElementStyle.None with { States = [StyleState.Refused] } };

    public Fin<ChartTable> Table(QuantityFormat format, Option<SKSize> room = default)
        => Fit.Map(fit => new ChartDrawing(this, format, fit.Plane, fit.Series, room.IfNone(static () => new SKSize(1024f, 1024f))).Table);
}
