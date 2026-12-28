using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.Intrinsics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Display.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Draws cameras on a view from above: where each stands, which way it looks and how much it sees, with their paths, marks, a scale and a north")]
public sealed record CameraPlan(CameraView Plan, Size Extent, params Seq<(Key Key, CameraView Camera)> Cameras) : View.Component {
    private sealed record Placement(Key Key, CameraView Camera, Vector2 Position, Vector2 Direction, Seq<Vector2> Field, GradientShape Fade);

    private const float Directed = 1f / 8f;

    [Description("Border of a plan that keeps the direction of every camera on it")]
    public const double Border = 1d / (1d - 2d * Directed);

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
    private static readonly Seq<PathEffect> s_dash = [PathEffect.Dash.Validated([3f, 3f]).ThrowIfFail() with { Fits = true }];
    private static readonly ColorValue s_gray = new ColorValue.Relative(new ColorValue.Ink(Ink.Strong), ColourSpace.Oklab) {
        Scale = Vector256.Create(1d, 0d, 0d, 1d),
    };

    public Option<ImageSource> Model { get; init; }

    [Description("Paths over the plan. The one of an aim is dashed")]
    public Seq<(Seq<Point3d> Points, bool Aim)> Traces { get; init; }

    public Seq<(Key Key, Point3d At)> Marks { get; init; }

    [Description("Points of a path a person drags over the plan, each at the height it has")]
    public Option<Bound<Seq<Point3d>>> Stations { get; init; }

    [Description("Draws all a camera sees up to its target, in place of its direction alone")]
    public bool Fields { get; init; }

    public bool Interactive { get; init; } = true;

    public HashSet<Key> Chosen { get; init; }

    public Option<Key> Hovered { get; init; }

    public Func<Key, Seq<Key>, (Behavior Behavior, AccessibilityProperties Accessibility)> Described { get; init; } = static (_, _) => (Behavior.None, AccessibilityProperties.Empty);

    public Option<string> North { get; init; }

    public Option<DocumentUnits> Units { get; init; }

    public Option<View> Corner { get; init; }

    // --- [PROJECTION]

    [Description("The view straight down on a space, along the axes of a plane")]
    public static Fin<CameraView> Above(Rhino.Geometry.Plane orientation, BoundingBox bounds, Size pixels, LengthUnit units, double minimumSpan, double border = Border)
        => from valid in Fault.Unless(orientation.IsValid && bounds.IsValid && pixels is { Width: > 0, Height: > 0 }
                && minimumSpan is > 0d and < double.PositiveInfinity && border is >= 1d and < double.PositiveInfinity,
                RhinoReason.Invalid, (orientation, bounds, pixels, minimumSpan, border))
           let basis = orientation with { Origin = bounds.Center }
           let local = new Box(basis, bounds.GetCorners())
           let aspect = (double)pixels.Width / pixels.Height
           let height = border * double.Max(minimumSpan, double.Max(local.Y.Length, local.X.Length / aspect))
           let width = height * aspect
           let clearance = double.Max(width, height)
           let origin = local.PointAt(0.5d, 0.5d, 1d) + clearance * basis.ZAxis
           let window = new FrustumWindow(-width / 2d, width / 2d, -height / 2d, height / 2d, clearance / 2d, local.Z.Length + clearance * 2d)
           from finite in Fault.Unless(local.IsValid && origin.IsValid && window.IsValid, RhinoReason.Invalid, bounds)
           select new CameraView(basis with { Origin = origin }, local.Center, new CameraLens.Parallel(window.ShorterHalf), window, pixels, units);


    private static Vector2 At(Transform drawn, Point3d point) => At(new Point2d(drawn * point));

    private static Vector2 At(Point2d point) => new((float)point.X, (float)point.Y);

    private Placement Placed(Transform drawn, Key key, CameraView camera) {
        CameraView shown = camera.In(Plan.Unit);
        double depth = shown.TargetDepth;
        Vector2 position = At(drawn, shown.Frame.Origin);
        Seq<Vector2> field = shown.Outline(new Interval(0d, depth), point => new Point2d(drawn * point)).IfFail([]).Map(At).Strict();
        return new Placement(key, camera, position, At(drawn, shown.Target) - position, field, Faded(field, At(drawn, shown.SheetAt(0d).Center), At(drawn, shown.SheetAt(depth).Center)));
    }

    private static GradientShape Faded(Seq<Vector2> outline, Vector2 near, Vector2 far) {
        Vector2 low = new(outline.Map(static at => at.X).Min(near.X), outline.Map(static at => at.Y).Min(near.Y));
        Vector2 size = new Vector2(outline.Map(static at => at.X).Max(near.X), outline.Map(static at => at.Y).Max(near.Y)) - low;
        UnitPoint from = Within(near);
        UnitPoint to = Within(far);
        return outline.Count < 3 || from == to || Vector2.DistanceSquared(near, far) < 1f
            ? new GradientShape.Radial(from) : new GradientShape.Axial(new UnitLine(from, to));

        UnitPoint Within(Vector2 at) => UnitPoint.Clamped(new(size.X is > 0f ? (at.X - low.X) / size.X : 0.5f, size.Y is > 0f ? (at.Y - low.Y) / size.Y : 0.5f));
    }

    // --- [DRAWING]

    public override View Build(BuildContext context)
        => (from x in AxisRange.Validated(0f, Extent.Width)
            from y in AxisRange.Validated(Extent.Height, 0f)
            from mapped in Plan.Map(CoordinateSystem.World, CoordinateSystem.Screen, normalizeScreen: true)
            select Build(context.Theme.Timing.Tone, new PlotPlane.Cartesian(x, y),
                Transform.Scale(Rhino.Geometry.Plane.WorldXY, Extent.Width, Extent.Height, 1d) * mapped))
            .IfFail(static error => new Text(error.Message) { Role = TypeRole.Note });

    private View Build(TimingCurve timing, PlotPlane plane, Transform drawn) {
        Seq<Placement> placed = Cameras.Map(row => Placed(drawn, row.Key, row.Camera)).Strict();
        Seq<(Key Key, Vector2 At)> marks = Marks.Map(mark => (mark.Key, At(drawn, mark.At))).Strict();
        Seq<View> fields = Fields
            ? Grouped(placed.Filter(static camera => camera.Field.Count >= 2), static camera => (camera.Position, camera.Field), (camera, group) =>
                Inked(new Figure.Path(camera.Field) { Closed = camera.Field.Count >= 3 }, new Key.Named(nameof(Fields)).Under(camera.Key), camera.Key,
                    s_field, Covered(camera, timing), (Behaving(camera.Key, group.Map(static peer => peer.Key)).Behavior, AccessibilityProperties.Empty)))
            : placed.Bind(Direction);
        Seq<View> traces = Traces.Map<View>(trace => Linework(trace.Points.Map(point => At(drawn, point)).Strict(), trace.Aim ? 0.42f : 0.76f, trace.Aim ? s_dash : []));
        Seq<View> keyed = marks.Map<View>(row => Inked(new Figure.Points([row.At]) { Marker = Some(s_diamond) }, row.Key, row.Key, s_mark,
            Pointed(timing) with { Fills = Seq<Paint>(Gray(0.58f)) },
            Behaving(row.Key, marks.Filter(peer => Near(peer.At, row.At)).Map(static peer => peer.Key))));
        Seq<View> cameras = Grouped(placed, static camera => Vector2.Round(camera.Position / 2f), (camera, _) =>
            Inked(new Figure.Points([camera.Position]) { Marker = Some(s_ring) }, camera.Key, camera.Key, s_camera, Pointed(timing),
                Behaving(camera.Key, placed.Filter(peer => Near(peer.Position, camera.Position)).Map(static peer => peer.Key))));
        return new Layers([
            .. Model.Map<View>(static image => new Image(image).Grown()).ToSeq(),
            new Plotted(plane, (fields + traces + keyed + cameras).Map<Positioned>(static view => view) + Legend()) { Width = Sizing.Fill, Height = Sizing.Fill },
            .. Stations.Map<View>(stations => new Interaction.Drag<Seq<Vector2>>(OnPlan(stations, drawn), Grips.Indexed(Lens.identity<Seq<Vector2>>())).Drawn(plane).Grown()).ToSeq(),
        ]).Grown();

        Seq<View> Grouped<T>(Seq<Placement> shown, Func<Placement, T> key, Func<Placement, Seq<Placement>, View> draw)
            => toSeq(from grouped in shown.GroupBy(key)
                     let peers = toSeq(grouped).Strict()
                     let front = (peers.Find(peer => IsHovered(peer.Key)) || peers.Find(peer => Chosen.Contains(peer.Key))).IfNone(() => peers[0])
                     orderby IsHovered(front.Key) ? 2 : Chosen.Contains(front.Key) ? 1 : 0
                     select draw(front, peers)).Strict();

        (Behavior Behavior, AccessibilityProperties Accessibility) Behaving(Key key, Seq<Key> nearby) => Interactive ? Described(key, nearby.Strict()) : (Behavior.None, AccessibilityProperties.Empty);

        static bool Near(Vector2 left, Vector2 right) => Vector2.DistanceSquared(left, right) <= Reach * Reach;
    }

    private bool IsHovered(Key key) => Hovered.Exists(held => held.Within(key));

    private Mark Inked(Figure figure, Key key, Key subject, StyleRole role, ViewStyle style, (Behavior Behavior, AccessibilityProperties Accessibility) details)
        => new(figure) {
            Key = Conversions.Present(Interactive, key),
            Inspect = false,
            Style = new ElementStyle(role) {
                States = toHashSet(Seq(Conversions.Present(Chosen.Contains(subject), StyleState.Chosen), Conversions.Present(IsHovered(subject), StyleState.Hovered)).Somes()),
                Rules = new([(role, style)]),
            },
            Behavior = details.Behavior,
            Accessibility = details.Accessibility,
        };

    private Seq<View> Direction(Placement camera) {
        float length = camera.Direction.Length();
        return length > 0f && float.IsFinite(length) ? Lines(camera.Direction / length) : [];

        Seq<View> Lines(Vector2 direction) {
            Vector2 across = new(-direction.Y, direction.X);
            float reach = Extent.Height * Directed;
            Vector2 eye = camera.Position;
            Vector2 tip = eye + direction * reach;
            float alpha = Chosen.Contains(camera.Key) || IsHovered(camera.Key) ? 0.76f : 0.42f;
            return new CameraMeasure.FieldOfView(CameraMeasureAxis.Horizontal).Of(camera.Camera).Match(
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

    private Seq<Positioned> Legend() {
        const float Inset = 10f;
        const float Tick = 3f;
        float baseline = Extent.Height - Inset;
        double width = Plan.Window.Width;
        return North.Map(north => Seq(
                new Positioned(new Vector2(Inset, Inset / 2f), Note(north)) { Align = UnitPoint.Top },
                Line(new(Inset - Tick, Inset * 2.5f), new(Inset, Inset * 2f), new(Inset + Tick, Inset * 2.5f)),
                Line(new(Inset, Inset * 2f), new(Inset, Inset * 3f)))).IfNone([])
            + Corner.Map(view => new Positioned(new Vector2(Extent.Width - Inset, baseline), view) { Align = UnitPoint.BottomTrailing }).ToSeq()
            + (from units in Units.Filter(static held => !LengthUnit.IsNone(held.Length))
               from domain in AxisRange.Validated(0f, (float)width).ToOption()
               from length in new Axis.Continuous(domain).Ticks(0.18f).Find(static item => item.Major && item.Value > 0f)
               let end = Inset + (float)(length.Value / width * Extent.Width)
               select Seq(
                   Line(new(Inset, baseline - Tick), new(Inset, baseline), new(end, baseline), new(end, baseline - Tick)),
                   new Positioned(new Vector2(Inset, baseline - Tick * 2f), Note(units.Format(length.Value))) { Align = UnitPoint.BottomLeading })).IfNone([]);

        static Positioned Line(params Seq<Vector2> points) => Linework(points, 0.65f);

        static Text Note(string text) => new(text) { Role = TypeRole.Note };
    }

    // --- [STATIONS]

    private Bound<Seq<Vector2>> OnPlan(Bound<Seq<Point3d>> stations, Transform drawn) {
        return stations.Focused(
            points => Some(points.Map(point => At(drawn, point)).Strict()),
            (points, placed) => placed.Map((at, index) => points.Find(point => At(drawn, point) == at)
                .Match<Fin<Point3d>>(Some: static point => point, None: () => Located(at, points.At(index) || points.Last))).Traverse(identity).As().Map(static moved => moved.Strict()));

        Fin<Point3d> Located(Vector2 at, Option<Point3d> beside)
            => from sight in Plan.Sight(new Point2d(at.X / Extent.Width, at.Y / Extent.Height))
               let level = Plan.Frame with { Origin = beside.IfNone(Plan.Target) }
               from along in Fault.Unless(Intersection.LinePlane(sight, level, out double crossing), RhinoReason.Missing, (at, level)).Map(_ => crossing)
               select sight.PointAt(along);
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

    private static ViewStyle Covered(Placement camera, TimingCurve timing) {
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
