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
    private static readonly Lock s_gate = new();
    private static WireRoute? s_installed;
    private static readonly Func<Option<(IParameter Source, IParameter Target)>, float, float> s_opaque = static (_, _) => 1f;

    public float Radius { get; init; }
    public Func<Option<(IParameter Source, IParameter Target)>, float, float> Opacity { get; init; } = s_opaque;
    public Func<IParameter, IParameter, Option<Polyline>>? Between { get; init; }

    // --- [ROUTES]

    public static WireRoute Straight { get; } = new(static (source, target) => [source.To3d(), target.To3d()]);

    public static WireRoute Orthogonal(float stub = 60f, float flat = 3f, float slope = 0.01f) {
        Nonnegative(stub, nameof(stub));
        Nonnegative(flat, nameof(flat));
        Nonnegative(slope, nameof(slope));
        return new((source, target) => {
            float rise = Math.Abs(target.Y - source.Y);
            float middle = float.Lerp(source.X, target.X, 0.5f);
            float track = (rise - 2f * stub) switch {
                >= 0f => float.Lerp(source.Y, target.Y, 0.5f),
                _ => Math.Max(source.Y, target.Y) + stub,
            };
            return (target.X >= source.X, rise < flat || rise < slope * (target.X - source.X)) switch {
                (true, true) => Straight.Path(source, target),
                (true, false) when rise is 0f || target.X == source.X => Straight.Path(source, target),
                (true, false) => [source.To3d(), new(middle, source.Y, 0d), new(middle, target.Y, 0d), target.To3d()],
                (false, _) => [source.To3d(), source.Move(stub, 0f).To3d(), new(source.X + stub, track, 0d), new(target.X - stub, track, 0d), target.Move(-stub, 0f).To3d(), target.To3d()],
            };
        });
    }

    private static void Nonnegative(float value, string parameter) {
        if (value is not (>= 0f and < float.PositiveInfinity)) throw new ArgumentOutOfRangeException(parameter, value, null);
    }

    public WireShape Shape(PointF source, PointF target) => new RoutedWire(this, source, target);

    public WireShape Shape(IParameterAttributes source, IParameterAttributes target) {
        if (!source.HasOutlet) throw new ArgumentException("The source parameter requires an outlet.", nameof(source));
        if (!target.HasInlet) throw new ArgumentException("The target parameter requires an inlet.", nameof(target));
        return new RoutedWire(this, source.Outlet, target.Inlet, Some((source.Owner, target.Owner)));
    }

    public Option<WireShape> Shape(Document document, WireEnds wire)
        => from source in Optional(document.Objects.FindParameter(wire.Source)?.Attributes as IParameterAttributes)
           where source.HasOutlet
           from target in Optional(document.Objects.FindParameter(wire.Target)?.Attributes as IParameterAttributes)
           where target.HasInlet && WireData.TryCreate(source.Owner, target.Owner, out _)
           select Shape(source, target);

    internal (Polyline Path, float Opacity) Resolve(PointF source, PointF target, Option<(IParameter Source, IParameter Target)> endpoints) {
        Point3d first = source.To3d();
        Point3d last = target.To3d();
        Polyline points = Between is { } route ? endpoints.Bind(pair => route(pair.Source, pair.Target)).IfNone(() => Path(source, target)) : Path(source, target);
        Polyline path = points is { Count: >= 2 } && points[0] == first && points[^1] == last && points.All(static point => point.IsValid && point.Z == 0d)
            ? new Polyline(points.Where((point, index) => index is 0 || point != points[index - 1]))
            : [first, last];
        using Curve? rounded = path.Count > 2 && Radius is > 0f and < float.PositiveInfinity
            ? path.FilletCorners(path.CornerFillets(Radius)) : null;
        using PolylineCurve? flattened = rounded?.ToPolyline(tolerance: 0.1, angleTolerance: 0d, minimumLength: 0d, maximumLength: 0d);
        Polyline drawn = flattened?.ToPolyline() ?? path;
        return (drawn, Opacity == s_opaque ? 1f : Opacity(endpoints, (float)drawn.Length) switch {
            > 0f and < 1f and var alpha => alpha,
            >= 1f => 1f,
            _ => 0f,
        });
    }

    // --- [INSTALLATION]

    internal static WireRoute Installed => Volatile.Read(ref s_installed) ?? Straight;

    public IO<Unit> Install
        => Scopes.Acquired(IO.lift(() => {
            lock (s_gate) {
                Type? current = WireShape.ShapeType;
                return Fault.Unless(current is null && s_installed is null, RhinoReason.Taken, current ?? typeof(RoutedWire)).Map(_ => {
                    Volatile.Write(ref s_installed, this);
                    WireShape.ShapeType = typeof(RoutedWire);
                    return unit;
                });
            }
        }), _ => IO.lift(static () => {
            lock (s_gate) {
                if (WireShape.ShapeType == typeof(RoutedWire)) WireShape.ShapeType = null;
                Volatile.Write(ref s_installed, null);
            }
        }).OnMainThread >> Redrawn).OnMainThread >> Redrawn;

    private static IO<Unit> Redrawn => IO.lift(static () => Optional(Editor.Instance).Iter(static editor => editor.Canvas.ScheduleRedraw())).OnMainThread;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RoutedWire : WireShape {

    // --- [STATE]

    private readonly Polyline _line;
    private readonly float _opacity;
    private PointF[]? _solid;
    private (PointF[] First, PointF[] Second)? _dashed;

    private PointF[] Solid => _solid ??= Points(_line);
    private (PointF[] First, PointF[] Second) Dashed {
        get {
            if (_dashed is { } cached) return cached;
            double middle = _line.ParameterAtLength(_line.Length / 2d);
            (PointF[] First, PointF[] Second) halves = middle > 0d && middle < _line.SegmentCount
                ? (Points(_line.Trim(0d, middle)), Points(_line.Trim(middle, _line.SegmentCount).AsEnumerable().Reverse()))
                : (Solid, []);
            _dashed = halves;
            return halves;
        }
    }

    public RoutedWire(PointF source, PointF target) : this(WireRoute.Installed, source, target) { }

    internal RoutedWire(WireRoute route, PointF source, PointF target, Option<(IParameter Source, IParameter Target)> endpoints = default) : base(source, target) {
        (_line, _opacity) = route.Resolve(source, target, endpoints);
        BoundingBox bounds = _line.BoundingBox;
        Bounds = RectangleF.FromSides((float)bounds.Min.X, (float)bounds.Min.Y, (float)bounds.Max.X, (float)bounds.Max.Y);
    }

    // --- [GEOMETRY]

    public override RectangleF Bounds { get; }

    public override PointF Project(PointF point) => Bounds.Width > 0f || Bounds.Height > 0f ? _line.ClosestPoint(point.To3d()).ToPointF() : Source;

    public override float DistanceTo(PointF point) => _opacity > 0f ? Project(point).Distance(point) : float.PositiveInfinity;

    public override bool Intersects(RectangleF box)
        => _opacity > 0f && Bounds.Left <= box.Right && Bounds.Right >= box.Left && Bounds.Top <= box.Bottom && Bounds.Bottom >= box.Top
            && (box.Contains(Source) || box.Contains(Target) || IntersectsSegments(box, Solid));

    private static bool IntersectsSegments(RectangleF box, PointF[] points)
        => Enumerable.Range(1, points.Length - 1).Any(index => new LineF(points[index - 1], points[index]).Intersect(box, out _, out _) > 0);

    private static PointF[] Points(IEnumerable<Point3d> line) => [.. line.Select(static point => point.ToPointF())];

    // --- [DRAWING]

    public override void Draw(Graphics graphics, Pen edge) {
        if (_opacity is 0f || _line.SegmentCount <= 0)
            return;
        using Pen? faded = _opacity is > 0f and < 1f && edge.Brush is SolidBrush solid
            ? new(solid.Color.WithA(solid.Color.A * _opacity), edge.Thickness) {
                DashStyle = edge.DashStyle, LineCap = edge.LineCap, LineJoin = edge.LineJoin, MiterLimit = edge.MiterLimit,
            }
            : null;
        Pen ink = faded ?? edge;
        if (ink.DashStyle is { IsSolid: false }) {
            (PointF[] first, PointF[] second) = Dashed;
            graphics.DrawLines(ink, first);
            if (second.Length > 1)
                graphics.DrawLines(ink, second);
        } else
            graphics.DrawLines(ink, Solid);
    }
}
