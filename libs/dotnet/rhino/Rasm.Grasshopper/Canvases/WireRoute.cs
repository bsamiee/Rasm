using System.Collections.Generic;
using Eto.Drawing;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record WireRoute(Func<PointF, PointF, Polyline> Path) {
    private static readonly Lock s_gate = new();
    private static readonly Atom<Option<WireRoute>> s_installed = Atom(Option<WireRoute>.None);

    public float Radius { get; init; }
    public Func<Option<(IParameter Source, IParameter Target)>, float, float> Opacity { get; init; } = static (_, _) => 1f;

    // --- [ROUTES]

    public static WireRoute Straight { get; } = new(static (source, target) => [source.To3d(), target.To3d()]);

    public static WireRoute Orthogonal(float stub = 60f, float flat = 3f, float slope = 0.01f)
        => new((source, target) => {
            float rise = Math.Abs(target.Y - source.Y);
            float middle = float.Lerp(source.X, target.X, 0.5f);
            float track = (rise - 2f * stub) switch {
                >= 0f => float.Lerp(source.Y, target.Y, 0.5f),
                _ => Math.Max(source.Y, target.Y) + stub,
            };
            return (target.X >= source.X, rise < flat || rise < slope * (target.X - source.X)) switch {
                (true, true) => Straight.Path(source, target),
                (true, false) => [source.To3d(), new(middle, source.Y, 0d), new(middle, target.Y, 0d), target.To3d()],
                (false, _) => [source.To3d(), source.Move(stub, 0f).To3d(), new(source.X + stub, track, 0d), new(target.X - stub, track, 0d), target.Move(-stub, 0f).To3d(), target.To3d()],
            };
        });

    // --- [INSTALLATION]

    internal static WireRoute Installed => s_installed.Value.IfNone(Straight);

    public IO<Unit> Install
        => Scopes.Acquired(IO.lift(() => {
            lock (s_gate) {
                Type? current = WireShape.ShapeType;
                return Fault.Unless(current is null && s_installed.Value.IsNone, RhinoReason.Taken, current ?? typeof(RoutedWire)).Map(_ => {
                    s_installed.Swap(_ => Some(this));
                    WireShape.ShapeType = typeof(RoutedWire);
                    return unit;
                });
            }
        }), _ => IO.lift(static () => {
            lock (s_gate) {
                Optional(WireShape.ShapeType).Filter(static type => type == typeof(RoutedWire)).Iter(static _ => WireShape.ShapeType = null);
                s_installed.Swap(static _ => None);
            }
        }) >> Redrawn) >> Redrawn;

    private static IO<Unit> Redrawn => IO.lift(static () => Optional(Editor.Instance).Iter(static editor => editor.Canvas.ScheduleRedraw()));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RoutedWire : WireShape {

    // --- [STATE]

    private readonly Polyline _line;
    private readonly float _opacity;
    private readonly Lazy<PointF[]> _solid;
    private readonly Lazy<Seq<PointF[]>> _dashed;

    public RoutedWire(PointF source, PointF target) : this(WireRoute.Installed, source, target) { }

    internal RoutedWire(WireRoute route, PointF source, PointF target) : base(source, target) {
        Polyline path = route.Path(source, target);
        using Curve? curve = path.Count > 2 && route.Radius > 0f ? path.FilletCorners(path.CornerFillets(route.Radius)) : null;
        using PolylineCurve? flat = curve?.ToPolyline(tolerance: 0.1, angleTolerance: 0d, minimumLength: 0d, maximumLength: 0d);
        _line = flat?.ToPolyline() ?? path;
        double length = _line.Length;
        Option<(IParameter Source, IParameter Target)> ends =
            from objects in Optional((Canvas.CurrentlyDrawingCanvas ?? Editor.Instance?.Canvas)?.Document?.Objects)
            from start in Optional(objects.FindByOutlet(source))
            from end in Optional(objects.FindByInlet(target))
            select (start, end);
        _opacity = route.Opacity(ends, (float)length);
        _solid = new(() => Points(_line));
        _dashed = new(() => {
            double middle = _line.ParameterAtLength(length / 2d);
            return [Points(_line.Trim(0d, middle)), Points(_line.Trim(middle, _line.SegmentCount).AsEnumerable().Reverse())];
        });
        BoundingBox bounds = _line.BoundingBox;
        Bounds = RectangleF.FromSides((float)bounds.Min.X, (float)bounds.Min.Y, (float)bounds.Max.X, (float)bounds.Max.Y);
    }

    // --- [GEOMETRY]

    public override RectangleF Bounds { get; }

    public override PointF Project(PointF point) => _line.ClosestPoint(point.To3d()).ToPointF();

    public override float DistanceTo(PointF point) => _opacity > 0f ? Project(point).Distance(point) : float.PositiveInfinity;

    public override bool Intersects(RectangleF box)
        => _opacity > 0f && Bounds.Intersects(box) && (box.Contains(Source) || box.Contains(Target) ||
            Enumerable.Range(0, _line.SegmentCount).Any(at => new LineF(_line[at].ToPointF(), _line[at + 1].ToPointF()).Intersect(box, out _, out _) > 0));

    private static PointF[] Points(IEnumerable<Point3d> line) => [.. line.Select(static point => point.ToPointF())];

    // --- [DRAWING]

    public override void Draw(Graphics graphics, Pen edge) {
        using Pen? faded = _opacity is > 0f and < 1f && edge.Brush is SolidBrush solid
            ? new(solid.Color.WithA(solid.Color.A * _opacity), edge.Thickness) {
                DashStyle = edge.DashStyle, LineCap = edge.LineCap, LineJoin = edge.LineJoin, MiterLimit = edge.MiterLimit,
            }
            : null;
        Pen ink = faded ?? edge;
        Seq<PointF[]> runs = (_opacity, ink.DashStyle) switch {
            ( > 0f, { IsSolid: false }) => _dashed.Value,
            ( > 0f, _) => [_solid.Value],
            _ => [],
        };
        runs.Iter(run => graphics.DrawLines(ink, run));
    }
}
