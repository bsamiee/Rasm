using System.Numerics;
using BitFaster.Caching.Lru;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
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
    public static readonly HiddenPolicy Collapse = new();
    public static readonly HiddenPolicy Reserve = new() { ReservesLayout = true };
    public static readonly HiddenPolicy Mute = new() { ReservesLayout = true, DrawsMuted = true };

    [IgnoreMember]
    public bool ReservesLayout { get; private init; }

    [IgnoreMember]
    public bool DrawsMuted { get; private init; }
}

public sealed record Chart(params Seq<Series> Series) : View.Component {
    private sealed record Fitting(Seq<Series> Series, Option<PlotPlane> Plane, AxisFit X, AxisFit Y, Stacking Stacking, Option<HashSet<Key>> Active);

    private static readonly FastConcurrentLru<Fitting, Fin<(PlotPlane Plane, Seq<Series> Series)>> s_fitted = new(capacity: 128);

    public Option<string> Title { get; init; }
    public ElementStyle PlotStyle { get; init; } = new(StyleRole.Well);
    public Seq<Pinned> Backgrounds { get; init; }
    public Seq<Pinned> Annotations { get; init; }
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

    internal string Caption(QuantityFormat format) => Title.IfNone(() => format.Listed(Series.Map(static held => held.Name)));

    private Fin<(PlotPlane Plane, Seq<Series> Series)> Fit {
        get {
            Selection visible = Visible;
            return s_fitted.GetOrAdd(new Fitting(Series, Plane, X, Y, Stacking,
                WhenHidden.ReservesLayout ? None : Some(toHashSet(Series.Filter(held => Shows(held, visible)).Map(static held => held.Key)))), static key => {
                    Seq<Series> active = key.Series.Filter(held => held.Plane.IsNone && held.Layout.Current.IsSome && key.Active.ForAll(keys => keys.Contains(held.Key))).Strict();
                    Option<PlotPlane> stated = key.Plane || (key.Series.ForAll(static held => held.Plane.IsSome) ? key.Series.Head.Bind(static held => held.Plane) : None);
                    return from across in stated.Match<Fin<Axis>>(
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
                    .Over(series.Fold(Reach.Empty, (reach, held) => reach.Joined(held.Reached(along))));
        }
    }

    // --- [DRAWING]

    public override View Drawn(Context context)
        => Fit.Match(
            Succ: fit => new ChartDrawing(this, context.Format, fit.Plane, fit.Series,
                Series.Exists(static held => held.Computed) ? new SKSize(context.Width, context.Height) : SKSize.Empty).Drawn(context),
            Fail: Refused);

    internal static View Refused(Error error) => new Text(error.Message) { Role = TypeRole.Note, Style = ElementStyle.None with { States = [StyleState.Refused] } };

    // --- [TABLE]

    public Fin<ChartTable> Table(QuantityFormat format, Option<SKSize> room = default)
        => Fit.Map(fit => new ChartDrawing(this, format, fit.Plane, fit.Series, room.IfNone(static () => new SKSize(1024f, 1024f))).Table);
}
