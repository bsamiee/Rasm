using System.Numerics;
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
using Rasm.Traversals;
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
    private sealed record Layer(AxisRange Domain, Samples Values, Func<Samples, Samples, Series> Rebuilt);

    public static readonly Stacking Overlap = new(static (series, _) => series);
    public static readonly Stacking Stacked = new(static (series, _) => Summed(series, normalized: false));
    public static readonly Stacking Normalized = new(static (series, _) => Summed(series, normalized: true));

    public static readonly Stacking Grouped = new(static (series, across) => {
        Seq<Option<Figure.Bars>> bars = series.Map(static held => held.Plotted.Bind(static figure => figure is Figure.Bars drawn ? Some(drawn) : None)).Strict();
        float widest = bars.Somes().Map(static held => (float)held.Width).Max(0f);
        return series.Map(static (held, index) => (Series: held, Index: index)).Traverse(held =>
            from drawn in bars[held.Index].ToFin(Fault.Of(ChartReason.Unstackable, held.Series.Name, held.Index))
            from width in Fraction.Validated((float)drawn.Width / series.Count)
            let offset = ((held.Index + 0.5f) / series.Count - 0.5f) * widest * across.Bandwidth * (float)drawn.Values.Spacing(drawn.Domain)
            from domain in AxisRange.Validated(drawn.Domain.From + offset, drawn.Domain.To + offset)
            select held.Series.Replotted(drawn with { Domain = domain, Width = width })).As();
    });

    [UseDelegateFromConstructor]
    internal partial Fin<Seq<Series>> Arranged(Seq<Series> series, Axis across);

    private static Fin<Seq<Series>> Summed(Seq<Series> series, bool normalized)
        => from layers in series.Traverse(static held => held.Plotted.Bind(figure => figure switch {
            Figure.Curve curve => Some(new Layer(curve.Domain, curve.Samples, (lower, upper) => held.Replotted(curve with { Samples = upper, Fill = curve.Fill.Map(_ => lower) }))),
            Figure.Bars bars => Some(new Layer(bars.Domain, bars.Values, (lower, upper) => held.Replotted(bars with { Values = upper, Floor = lower }))),
            Figure.Path or Figure.Region or Figure.Grid or Figure.Points or Figure.Box or Figure.Field or Figure.Label => None,
        }).ToFin(Fault.Of(ChartReason.Unstackable, held.Name))).As()
           from _ in Fault.Unless(layers.ForAll(layer => layer.Domain == layers[0].Domain && layer.Values.Items.Length == layers[0].Values.Items.Length), ChartReason.Uneven,
               layers.Map(static layer => (layer.Domain, layer.Values.Items.Length)))
           select Placed(layers, normalized);

    private static Seq<Series> Placed(Seq<Layer> layers, bool normalized) {
        (double Above, double Below)[] levels = new (double, double)[layers.Head.Map(static layer => layer.Values.Items.Length).IfNone(0)];
        double[] shares = normalized ? [.. levels.Select((_, at) => layers.Sum(layer => Math.Abs(Finite(layer.Values.Items[at]))))] : [];
        return layers.Offsets(levels, static (held, layer) => [.. held.Zip(layer.Values.Items, static (level, value) =>
            value < 0f ? (level.Above, level.Below + Finite(value)) : (level.Above + Finite(value), level.Below))], (layer, held) => {
                double Floor(float value, int at) => value < 0f ? held[at].Below : held[at].Above;
                double Share(double value, int at) => normalized && shares[at] > 0d ? value / shares[at] : value;
                return layer.Rebuilt(Samples.Of(layer.Values.Items.Select((value, at) => Share(Floor(value, at), at))),
                    Samples.Of(layer.Values.Items.Select((value, at) => Share(Floor(value, at) + value, at))));
            }).Strict();

        static double Finite(float value) => float.IsFinite(value) ? value : 0d;
    }
}

public readonly union ChartTool(Interaction, Brush, MeasuredPath, ImageMark, Bound<Vector2>);

public sealed record MeasuredPath(Bound<Seq<Vector2>> Points) {
    public bool Closed { get; init; }
}

public sealed record LinkedCursor {
    public Option<Vector2> At { get; init; }
    public Option<PlotChannel> Channel { get; init; }
    public Option<(Key Series, DataPoint Datum, Option<Key> Key)> Point { get; init; }

    public bool Compatible(PlotPlane plane, Option<PlotChannel> target)
        => At.Filter(Figure.Placeable).Exists(at => Channel.Match(
            Some: channel => channel.Compatible(plane, target),
            None: () => target.IsNone && plane.Dimensions.ForAll(held => held.Axis.Contains(held.Axis.Domain, held.Along.Of(at)))));
}

public sealed record Chart(params Seq<Series> Series) : View.Component {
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
    public Option<Seq<AxisGuide>> Guides { get; init; }
    public Stacking Stacking { get; init; } = Stacking.Overlap;

    // --- [PANELS]

    public Option<(UnitPoint At, PhysicalAxis Swatches, PhysicalAxis Ramp)> Legend { get; init; } = (UnitPoint.TopTrailing, PhysicalAxis.Vertical, PhysicalAxis.Horizontal);
    public Option<UnitPoint> Minimap { get; init; }
    public Option<UnitPoint> Zooms { get; init; }
    public Seq<(UnitPoint At, View View)> Controls { get; init; }
    public Seq<(string Name, PlotPlane Plane)> Saved { get; init; }
    public Option<Vector2> Pointer { get; init; }
    public UnitPoint PointerAlign { get; init; } = UnitPoint.BottomLeading;
    public UnitPoint StatusAlign { get; init; } = UnitPoint.Start;

    // --- [VISIBILITY]

    public Option<Bound<Selection>> Shown { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public HashSet<Key> Hidden { get; init; }
    public HashSet<Key> Isolated { get; init; }
    public HiddenPolicy WhenHidden { get; init; } = HiddenPolicy.Collapse;
    public float Overscan { get; init; } = 0.25f;

    // --- [TOOLS]

    public Seq<ChartTool> Tools { get; init; }
    public Option<PlotChannel> Channel { get; init; }
    public Option<Bound<Option<LinkedCursor>>> Cursor { get; init; }
    public Option<Bound<Option<(AxisRange Range, PlotChannel Channel)>>> Range { get; init; }
    public Option<Func<PlotPlane, Nearest, View>> Readout { get; init; }
    public Option<HashSet<PhysicalAxis>> CrosshairAxes { get; init; }
    public Option<Func<Option<Vector2>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<Option<Nearest>, IO<Unit>>> Pointed { get; init; }

    // --- [MEASURES]

    public Option<Bound<float>> Playhead { get; init; }
    public Option<SequenceDomain> Sequence { get; init; }
    public bool Ruler { get; init; }
    public Func<Vector2, Vector2, float> Distance { get; init; } = Vector2.Distance;
    public Option<Notation> DistanceNotation { get; init; }

    // --- [FITTING]

    public new Fin<PlotPlane> Fitted => Fit().Map(static fit => fit.Plane);

    private Fin<(PlotPlane Plane, Seq<Series> Series, Selection Selection, HashSet<Key> Active)> Fit() {
        Selection selection = Shown.Bind(static shown => shown.Value).IfNone(() => new Selection.Many(Series.Filter(static held => held.Visible).Map(static held => held.Key).Distinct().Strict()));
        HashSet<Key> keys = toHashSet(selection.Ordered);
        HashSet<Key> active = toHashSet(Series.Filter(held => keys.Contains(held.Key) && Shows(held.Key, held.Plotted.Map(_ => held.Key), held.Value)).Map(static held => held.Key));
        Seq<Series> shared = Series.Filter(held => held.Plane.IsNone && held.Marks.Current.IsSome && (WhenHidden.ReservesLayout || active.Contains(held.Key))).Strict();
        Option<PlotPlane> stated = Plane || Series.Head.Bind(static held => held.Plane).Filter(_ => Series.ForAll(static held => held.Plane.IsSome));
        Seq<string> repeated = toSeq(Series.GroupBy(static held => held.Key).Where(static held => held.Skip(1).Any()).Select(static held => held.First().Name)).Strict();
        return from distinct in Fault.Unless(repeated.IsEmpty, ChartReason.Repeated, string.Join(", ", repeated))
               from across in stated.Match(Some: static plane => plane.Ruler(PhysicalAxis.Horizontal), None: () => Measured(shared, PhysicalAxis.Horizontal, X))
               from arranged in Stacking.Arranged(shared, across)
               from plane in stated.Match(Some: static plane => plane,
                   None: () => Measured(arranged, PhysicalAxis.Vertical, Y).Map<PlotPlane>(up => new PlotPlane.Cartesian(across, up)))
               select (plane, Stacking == Stacking.Overlap ? Series : arranged.Count == Series.Count ? arranged : Combined(arranged), selection, active);

        Seq<Series> Combined(Seq<Series> arranged) {
            HashMap<Key, Series> placed = toHashMap(arranged.Map(static held => (held.Key, held)));
            return Series.Map(held => placed.Find(held.Key).IfNone(held)).Strict();
        }

        Fin<Axis> Measured(Seq<Series> series, PhysicalAxis along, AxisFit given) {
            AxisFit fit = given is null ? series.Map(held => along.Map(horizontal: held.X, vertical: held.Y)).Find(static held => held is not null).IfNone(given) : given;
            DataExtent Extent() => series.Fold(DataExtent.Empty, (extent, held) => extent.Joined(held.Extent(along, this)));
            return fit switch {
                Axis axis => axis,
                Func<DataExtent, Fin<Axis>> read => read(Extent()),
                Scale scale => Axis.Over(scale)(Extent()),
                null => Axis.Over(Scale.Free)(Extent()),
            };
        }
    }

    internal bool Shows(Key key, Option<Key> series, Option<double> value)
        => !Hidden.Contains(key) && (Isolated.IsEmpty || Isolated.Contains(key) || series.ForAll(Isolated.Contains)) && Color.ForAll(color => value.ForAll(color.Shows));

    // --- [DRAWING]

    private Fin<ChartDrawing> Drawing(QuantityFormat format, SKSize room, Option<BuildContext> context = default)
        => context.Map(scope => scope.Remembered((Series, Plane, X, Y, Stacking, WhenHidden.ReservesLayout, Shown.Bind(static shown => shown.Value), Hidden, Isolated,
                Color.Bind(static color => color.Window.Map(window => (color.Axis, window)))),
                _ => Fit())).IfNone(Fit)
            .Map(fit => new ChartDrawing(this, fit.Selection, fit.Active, format, fit.Plane, fit.Series, room, context));

    public override View Build(BuildContext context)
        => Drawing(context.Format, Series.Exists(static held => held.Placement.IsSome || held.Plane.IsSome) ? new SKSize(context.Width, context.Height) : SKSize.Empty, context)
            .Match(Succ: drawing => drawing.Build(context), Fail: Refused);

    public Fin<Seq<(Series Series, PlotFrame Frame, uint Ordinal, Option<ColorAxis> Color)>> Plots(QuantityFormat format, SKSize room)
        => Drawing(format, room).Map(static drawing => drawing.Plots);

    public Fin<Seq<(Series Series, string Summary, Option<Figure.Box> Distribution, Seq<(DataPoint Datum, Option<Key> Key, string Formatted)> Rows)>> Table(QuantityFormat format, Option<SKSize> room = default)
        => Drawing(format, room.IfNone(static () => new SKSize(1024f, 1024f))).Map(static drawing => drawing.Table);

    internal static View Refused(Error error) => new Text(error.Message) { Role = TypeRole.Note, Style = ElementStyle.None with { States = [StyleState.Refused] } };
}
