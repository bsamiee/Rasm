using System.Collections.Generic;
using Eto.Drawing;
using Grasshopper2.Doc;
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
    private static readonly Atom<Option<WireRoute>> s_installed = Atom(Option<WireRoute>.None);

    public float Radius { get; init; }
    public Func<Option<(IParameter Source, IParameter Target)>, float, float> Opacity { get; init; } = static (_, _) => 1f;

    // --- [ROUTES]

    public static WireRoute Straight { get; } = new(static (source, target) => [source.To3d(), target.To3d()]);

    public static WireRoute Orthogonal(float stub = 60f, float flat = 3f, float slope = 0.01f)
        => new((source, target) => {
            float rise = Math.Abs(target.Y - source.Y);
            float middle = (source.X + target.X) / 2f;
            float track = (rise - 2f * stub) switch {
                >= 0f => (source.Y + target.Y) / 2f,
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
        => from free in IO.lift(() => Fault.Unless(WireShape.ShapeType is null, RhinoReason.Taken, WireShape.ShapeType))
           from routed in Products.Acquired(
               IO.lift(() => s_installed.Swap(_ => Some(this))).Bind(static _ => IO.lift(static () => WireShape.ShapeType = typeof(RoutedWire))),
               static _ => when(
                       IO.lift(static () => WireShape.ShapeType == typeof(RoutedWire)),
                       IO.lift(static () => s_installed.Swap(static _ => None)).Bind(static _ => IO.lift(static () => WireShape.ShapeType = null)).Map(static _ => unit))
                   .As()
                   .Bind(static _ => Redrawn))
           from redrawn in Redrawn
           select unit;

    private static IO<Unit> Redrawn => IO.lift(static () => Optional(Editor.Instance).Iter(static editor => editor.Canvas.ScheduleRedraw()));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RoutedWire : WireShape {

    // --- [STATE]

    private const double Deviation = 0.1;

    private readonly Polyline _line;
    private readonly float _opacity;
    private readonly Lazy<PointF[][]> _solid;
    private readonly Lazy<PointF[][]> _dashed;

    public RoutedWire(PointF source, PointF target) : this(WireRoute.Installed, source, target) { }

    internal RoutedWire(WireRoute route, PointF source, PointF target) : base(source, target) {
        _line = Flattened(route, source, target);
        _opacity = route.Opacity(Ends(source, target), (float)_line.Length);
        _solid = new(() => [Points(_line)]);
        _dashed = new(() => Dashed(_line));
        Bounds = Boxed(_line.BoundingBox);
    }

    // --- [GEOMETRY]

    public override RectangleF Bounds { get; }

    public override PointF Project(PointF point) => _line.ClosestPoint(point.To3d()).ToPointF();

    public override float DistanceTo(PointF point) => _opacity > 0f ? Project(point).Distance(point) : float.PositiveInfinity;

    public override bool Intersects(RectangleF box)
        => _opacity > 0f && Bounds.Intersects(box) && (box.Contains(Source) || toSeq(_line.GetSegments()).Exists(segment => new LineF(segment.From.ToPointF(), segment.To.ToPointF()).Intersect(box, out _, out _) > 0));

    private static Polyline Flattened(WireRoute route, PointF source, PointF target)
        => (route.Path(source, target), route.Radius) switch {
            ( { Count: > 2 } path, > 0f and var radius) => Filleted(path, radius),
            var (path, _) => path,
        };

    private static Polyline Filleted(Polyline path, float radius) {
        using Curve curve = path.FilletCorners(path.CornerFillets(radius));
        using PolylineCurve? flat = curve.ToPolyline(Deviation, 0d, 0d, 0d);
        return Optional(flat).Map(static held => held.ToPolyline()).IfNone(path);
    }

    private static Option<(IParameter Source, IParameter Target)> Ends(PointF source, PointF target)
        => from objects in Optional((Canvas.CurrentlyDrawingCanvas ?? Editor.Instance?.Canvas)?.Document?.Objects)
           from start in Optional(objects.FindByOutlet(source))
           from end in Optional(objects.FindByInlet(target))
           select (start, end);

    private static PointF[][] Dashed(Polyline line) {
        double middle = line.ParameterAtLength(line.Length / 2d);
        return [Points(line.Trim(0d, middle)), Points(line.Trim(middle, line.Count - 1).AsEnumerable().Reverse())];
    }

    private static RectangleF Boxed(BoundingBox box) => RectangleF.FromSides((float)box.Min.X, (float)box.Min.Y, (float)box.Max.X, (float)box.Max.Y);

    private static PointF[] Points(IEnumerable<Point3d> line) => [.. line.Select(static point => point.ToPointF())];

    // --- [DRAWING]

    public override void Draw(Graphics graphics, Pen edge) {
        using Pen? faded = _opacity is > 0f and < 1f && edge.Brush is SolidBrush solid
            ? new(solid.Color.WithA(solid.Color.A * _opacity), edge.Thickness) { DashStyle = edge.DashStyle, LineCap = edge.LineCap, LineJoin = edge.LineJoin, MiterLimit = edge.MiterLimit }
            : null;
        Seq<PointF[]> runs = _opacity switch {
            <= 0f => [],
            _ when edge.DashStyle is { IsSolid: false } => toSeq(_dashed.Value),
            _ => toSeq(_solid.Value),
        };
        runs.Iter(run => graphics.DrawLines(faded ?? edge, run));
    }
}
