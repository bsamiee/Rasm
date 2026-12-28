using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.Intrinsics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rhino;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlanTrace(Seq<Point3d> Points, bool Aim = false);

public sealed record PlanMark(Key Key, Point3d At);

public sealed record CameraPlan(PlanProjection Projection, Size Extent, params Seq<PlanCamera> Cameras) : View.Component {
    private const float Reach = 8f;

    private static readonly StyleRole s_field = new();
    private static readonly StyleRole s_camera = new();
    private static readonly StyleRole s_mark = new();
    private static readonly StyleRole s_trace = new();
    private static readonly Marker s_ring = Symbol(3.5f, static (grid, center) => {
        float hole = center - 2f * grid.Stem;
        return string.Create(CultureInfo.InvariantCulture,
            $"M{center + center} {center}A{center} {center} 0 1 1 0 {center}A{center} {center} 0 1 1 {center + center} {center}ZM{center + hole} {center}A{hole} {hole} 0 1 0 {center - hole} {center}A{hole} {hole} 0 1 0 {center + hole} {center}Z");
    });
    private static readonly Marker s_diamond = Symbol(5f, static (grid, center) =>
        string.Create(CultureInfo.InvariantCulture, $"M{center} 0L{grid.Size} {center}L{center} {grid.Size}L0 {center}Z"));
    private static readonly Seq<PathEffect> s_dash = [PathEffect.Dash.Validated([3f, 3f]).ThrowIfFail()];
    private static readonly ColorValue s_gray = new ColorValue.Relative(new ColorValue.Ink(Ink.Strong), ColourSpace.Oklab) {
        Scale = Vector256.Create(1d, 0d, 0d, 1d),
    };

    public Option<ImageSource> Model { get; init; }

    public Seq<PlanTrace> Traces { get; init; }

    public Seq<PlanMark> Marks { get; init; }

    public Option<Bound<Seq<Point3d>>> Stations { get; init; }

    public bool Fields { get; init; }

    public bool Interactive { get; init; } = true;

    public HashSet<Key> Chosen { get; init; }

    public Option<Key> Hovered { get; init; }

    public Func<Key, Seq<Key>, (Behavior Behavior, Accessible Spoken)> Described { get; init; } = static (_, _) => (Behavior.None, Accessible.Derived);

    public Option<string> North { get; init; }

    public Option<DocumentUnits> Units { get; init; }

    public Option<View> Corner { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        PlotPlane plane = new PlotPlane.Cartesian(new Axis.Linear(AxisRange.Validated(0f, Extent.Width).ThrowIfFail()),
            new Axis.Linear(AxisRange.Validated(Extent.Height, 0f).ThrowIfFail()));
        TimingCurve timing = context.Theme.Timing.Tone;
        Seq<(PlanMark Mark, Vector2 At)> marks = Marks.Map(mark => (mark, Projection.Place(mark.At, Extent))).Strict();
        Seq<View> fields = Fields
            ? Grouped(Cameras.Filter(static camera => camera.Field.Count >= 2), static camera => (camera.Position, camera.Field), (camera, group) =>
                Inked(new Figure.Path(camera.Field) { Closed = camera.Field.Count >= 3 }, new Key.Named(nameof(Fields)).Under(camera.Key), camera.Key,
                    s_field, Covered(camera, timing), (Behaving(camera.Key, group.Map(static peer => peer.Key)).Behavior, Accessible.Derived)))
            : Cameras.Bind(Direction);
        Seq<View> traces = Traces.Map<View>(trace => Linework(trace.Points.Map(point => Projection.Place(point, Extent)).Strict(), trace.Aim ? 0.42f : 0.76f, trace.Aim ? s_dash : []));
        Seq<View> keyed = marks.Map<View>(row => Inked(new Figure.Points([row.At]) { Marker = Some(s_diamond) }, row.Mark.Key, row.Mark.Key, s_mark,
            Pointed(timing) with { Fills = Seq<Paint>(new Paint.Solid(Gray(0.58f))) },
            Behaving(row.Mark.Key, marks.Filter(peer => Near(peer.At, row.At)).Map(static peer => peer.Mark.Key))));
        Seq<View> cameras = Grouped(Cameras, static camera => Vector2.Round(camera.Position / 2f), (camera, _) =>
            Inked(new Figure.Points([camera.Position]) { Marker = Some(s_ring) }, camera.Key, camera.Key, s_camera, Pointed(timing),
                Behaving(camera.Key, Cameras.Filter(peer => Near(peer.Position, camera.Position)).Map(static peer => peer.Key))));
        return new Layers([
            .. Model.Map<View>(static image => new Image(image).Grown()).ToSeq(),
            new Plotted(plane, (fields + traces + keyed + cameras).Map(view => new Pinned(plane.Center, view)) + Legend(plane)) { BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill) },
            .. Stations.Map<View>(stations => new Interaction.Drag<Seq<Vector2>>(OnPlan(stations), Grips.Indexed(Lens.identity<Seq<Vector2>>())).Drawn(plane).Grown()).ToSeq(),
        ]).Grown();

        Seq<View> Grouped<T>(Seq<PlanCamera> shown, Func<PlanCamera, T> key, Func<PlanCamera, Seq<PlanCamera>, View> draw)
            => toSeq(from grouped in shown.GroupBy(key)
                     let peers = toSeq(grouped).Strict()
                     let front = (peers.Find(peer => IsHovered(peer.Key)) || peers.Find(peer => Chosen.Contains(peer.Key))).IfNone(() => peers[0])
                     orderby IsHovered(front.Key) ? 2 : Chosen.Contains(front.Key) ? 1 : 0
                     select draw(front, peers)).Strict();

        (Behavior Behavior, Accessible Spoken) Behaving(Key key, Seq<Key> nearby) => Interactive ? Described(key, nearby.Strict()) : (Behavior.None, Accessible.Derived);

        static bool Near(Vector2 left, Vector2 right) => Vector2.DistanceSquared(left, right) <= Reach * Reach;
    }

    private bool IsHovered(Key key) => Hovered.Exists(held => held.Within(key));

    private Mark Inked(Figure figure, Key key, Key subject, StyleRole role, ViewStyle style, (Behavior Behavior, Accessible Spoken) details)
        => new(figure) {
            Key = Conversions.Present(Interactive, key),
            Inspect = false,
            Style = new ElementStyle(role) {
                States = toHashSet(Seq(Conversions.Present(Chosen.Contains(subject), StyleState.Chosen), Conversions.Present(IsHovered(subject), StyleState.Hovered)).Somes()),
                Rules = new([(role, style)]),
            },
            Behavior = details.Behavior,
            Spoken = details.Spoken,
        };

    private Seq<View> Direction(PlanCamera camera) {
        float length = camera.Direction.Length();
        return length > 0f && float.IsFinite(length) ? Lines(camera.Direction / length) : [];

        Seq<View> Lines(Vector2 direction) {
            Vector2 across = new(-direction.Y, direction.X);
            float reach = Extent.Height / 8f;
            Vector2 eye = camera.Position;
            Vector2 tip = eye + direction * reach;
            float alpha = Chosen.Contains(camera.Key) || IsHovered(camera.Key) ? 0.76f : 0.42f;
            return camera.Camera.HorizontalFieldOfView.Match(
                Some: angle => {
                    (float sine, float cosine) = float.SinCos((float)angle / 2f);
                    Vector2 center = eye + direction * (reach * cosine);
                    Vector2 side = across * (reach * sine);
                    return Seq<View>(Linework([center - side, eye, center + side], alpha));
                },
                None: () => {
                    Vector2 side = across * (reach / 4f);
                    return Seq<View>(Linework([eye - side, tip - side], alpha), Linework([eye + side, tip + side], alpha));
                }).Add(Linework([tip - direction * (reach / 5f), tip], alpha));
        }
    }

    // --- [LEGEND]

    private Seq<Pinned> Legend(PlotPlane plane) {
        const float Inset = 10f;
        const float Tick = 3f;
        float baseline = Extent.Height - Inset;
        double width = Projection.Camera.Window.Width;
        return North.Map(north => Seq(
                new Pinned(new Vector2(Inset, Inset / 2f), Note(north)) { Align = UnitPoint.Top },
                Line(new(Inset - Tick, Inset * 2.5f), new(Inset, Inset * 2f), new(Inset + Tick, Inset * 2.5f)),
                Line(new(Inset, Inset * 2f), new(Inset, Inset * 3f)))).IfNone([])
            + Corner.Map(view => new Pinned(new Vector2(Extent.Width - Inset, baseline), view) { Align = UnitPoint.BottomTrailing }).ToSeq()
            + (from units in Units.Filter(static held => !LengthUnit.IsNone(held.Length))
               from domain in AxisRange.Validated(0f, (float)width).ToOption()
               from length in new Axis.Linear(domain).Ticks(0.18f).Find(static item => item.Major && item.Value > 0f)
               let end = Inset + (float)(length.Value / width * Extent.Width)
               select Seq(
                   Line(new(Inset, baseline - Tick), new(Inset, baseline), new(end, baseline), new(end, baseline - Tick)),
                   new Pinned(new Vector2(Inset, baseline - Tick * 2f), Note(units.Format(length.Value))) { Align = UnitPoint.BottomLeading })).IfNone([]);

        Pinned Line(params Seq<Vector2> points) => new(plane.Center, Linework(points, 0.65f));

        static Text Note(string text) => new(text) { Role = TypeRole.Note };
    }

    // --- [STATIONS]

    private Bound<Seq<Vector2>> OnPlan(Bound<Seq<Point3d>> stations) {
        return stations.Focused(
            points => Some(points.Map(point => Projection.Place(point, Extent)).Strict()),
            (points, placed) => placed.Map((at, index) => points.Find(point => Projection.Place(point, Extent) == at)
                .Match(Some: static point => Fin.Succ(point), None: () => Located(at, points.At(index) || points.Last))).Traverse(identity).As().Map(static moved => moved.Strict()));

        Fin<Point3d> Located(Vector2 at, Option<Point3d> beside)
            => Projection.Locate(new Point2d(at.X / Extent.Width, at.Y / Extent.Height),
                Projection.Camera.Pose.Frame with { Origin = beside.IfNone(Projection.Camera.Pose.Target) });
    }

    // --- [STYLES]

    private static ColorValue Gray(float alpha) => s_gray with { Alpha = Fraction.Clamped(alpha) };

    private static Mark Linework(Seq<Vector2> points, float alpha, Seq<PathEffect> patterns = default)
        => new(new Figure.Path(points)) {
            Inspect = false,
            Style = new ElementStyle(s_trace) {
                Rules = new([(s_trace, ViewStyle.Unpainted with {
                    Strokes = Seq(new Stroke(Gray(alpha)) { Patterns = patterns.IsEmpty ? [] : [patterns] }),
                    Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 0.8f })],
                })]),
            },
        };

    private static ViewStyle Covered(PlanCamera camera, TimingCurve timing) {
        ViewStyle pointed = Emphasis(0.31f, 0.92f, 1.1f);
        return Emphasis(0.075f, 0.22f, 0.5f) with {
            States = [(StyleState.Chosen, Emphasis(0.2f, 0.68f, 0.85f)), (StyleState.Hovered, pointed), (StyleState.Focused, pointed)],
            Transition = timing,
        };

        ViewStyle Emphasis(float fill, float edge, float width)
            => new() {
                Fills = camera.Field.Count < 3 ? [] : Seq<Paint>(new Paint.Gradient(new ColorRamp.Smooth([]), camera.Fade) {
                    Stops = [(Gray(fill), Fraction.MinValue), (Gray(fill * 0.42f), Fraction.Half), (Gray(0f), Fraction.MaxValue)],
                }),
                Strokes = Seq(new Stroke(new ColorValue.Relative(new ColorValue.Mixed(new ColorValue.Fill(), s_gray, Fraction.Clamped(edge)), ColourSpace.Oklab) {
                    Scale = Vector256.Create(1d, 0d, 0d, 0d), Offset = Vector256.Create(0d, 0d, 0d, 1d),
                })),
                Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = width })],
            };
    }

    private static ViewStyle Pointed(TimingCurve timing) {
        ViewStyle pointed = Stroked(1f);
        return Stroked(0.68f) with {
            Fills = Seq<Paint>(),
            Lengths = [(LengthProperty.Reach, new StyleLength(Reach))],
            States = [(StyleState.Chosen, Stroked(0.87f)), (StyleState.Hovered, pointed), (StyleState.Focused, pointed)],
            Transition = timing,
        };

        static ViewStyle Stroked(float alpha) => new() { Strokes = Seq(new Stroke(Gray(alpha))) };
    }

    private static Marker Symbol(float size, Func<IconGrid, float, string> outline)
        => new(new Rasm.Skia.Media.Icon.Outlined(new Shape.Icon(IconGrid.Lucide, Shape.Outlined.Validated(outline(IconGrid.Lucide, IconGrid.Lucide.Size / 2f)).ThrowIfFail())), size);
}
