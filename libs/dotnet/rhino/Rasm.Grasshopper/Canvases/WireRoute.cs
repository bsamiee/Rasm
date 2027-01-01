using System.Collections.Generic;
using CoreGraphics;
using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WireRoute(Func<PointF, PointF, Polyline> Path) {
    private sealed class Drawing(Canvas canvas, Document document, Dictionary<Seq<Point3d>, Polyline> prior) {
        private readonly Thread _thread = Thread.CurrentThread;

        internal bool Current => Thread.CurrentThread == _thread && ReferenceEquals(canvas.Document, document);
        internal Dictionary<Seq<Point3d>, Polyline> Rounded => field ??= [];

        private Dictionary<(PointF Source, PointF Target), (IParameter Source, IParameter Target)> Pairs
            => field ??= toSeq(document.Objects.AllWires).Choose(wire => Sockets(document, wire))
                .GroupBy(static pair => (pair.Source.Outlet, pair.Target.Inlet), static pair => (pair.Source.Owner, pair.Target.Owner))
                .Where(static group => group.Count() is 1).ToDictionary(static group => group.Key, static group => group.Single());

        internal Option<(IParameter Source, IParameter Target)> Find(PointF source, PointF target)
            => Pairs.TryGetValue((source, target), out (IParameter Source, IParameter Target) pair) ? Some(pair) : None;

        internal Polyline Fillet(Polyline path, Func<Polyline, Polyline> round) {
            Seq<Point3d> vertices = toSeq(path).Strict();
            return Rounded[vertices] = prior.TryGetValue(vertices, out Polyline? line) || Rounded.TryGetValue(vertices, out line) ? line : round(path);
        }
    }

    private static readonly Atom<Option<WireRoute>> s_installed = Atom(Option<WireRoute>.None);
    private static readonly Func<Option<(IParameter Source, IParameter Target)>, float, float> s_opaque = static (_, _) => 1f;
    private static readonly Func<IParameter, IParameter, Option<Polyline>> s_default = static (_, _) => None;

    public static WireRoute Straight { get; } = new(static (source, target) => [source.To3d(), target.To3d()]);

    private Atom<Option<Drawing>>? Active { get; init; }
    public float Radius { get; init; }
    public double Deviation { get; init; } = 0.1;
    public Func<Option<(IParameter Source, IParameter Target)>, float, float> Opacity { get; init; } = s_opaque;
    public Func<IParameter, IParameter, Option<Polyline>> Between { get; init; } = s_default;

    internal static WireRoute Installed => s_installed.Value.IfNone(Straight);

    // --- [ROUTES]

    public static WireRoute Orthogonal(float stub = 60f, float flat = 3f, float slope = 0.01f) {
        (float clearance, float level, float grade) = (Measured(stub, nameof(stub)), Measured(flat, nameof(flat)), Measured(slope, nameof(slope)));
        return new((source, target) => (Rise: float.Abs(target.Y - source.Y), Run: target.X - source.X) switch {
            (var rise, >= 0f and var run) when rise < level || rise < grade * run || rise is 0f || run is 0f => Straight.Path(source, target),
            (_, >= 0f) => [source.To3d(), new(float.Lerp(source.X, target.X, 0.5f), source.Y, 0d), new(float.Lerp(source.X, target.X, 0.5f), target.Y, 0d), target.To3d()],
            (var rise, _) => Wrapped(source, target, clearance, (rise - 2f * clearance) switch {
                >= 0f => float.Lerp(source.Y, target.Y, 0.5f),
                _ => float.Max(source.Y, target.Y) + clearance,
            }),
        });
    }

    private static Polyline Wrapped(PointF source, PointF target, float stub, float track)
        => [source.To3d(), source.Move(stub, 0f).To3d(), new(source.X + stub, track, 0d), new(target.X - stub, track, 0d), target.Move(-stub, 0f).To3d(), target.To3d()];

    private static float Measured(float value, string parameter)
        => value is >= 0f and < float.PositiveInfinity ? value : throw new ArgumentOutOfRangeException(parameter, value, message: null);

    // --- [SHAPES]

    public WireShape Shape(PointF source, PointF target) => new RoutedWire(this, source, target);

    public Fin<WireShape> Shape(IParameterAttributes source, IParameterAttributes target)
        => Fault.Unless(source.HasOutlet, RhinoReason.Missing, (source.Owner.InstanceId, nameof(source.Outlet)))
            .Bind(_ => Fault.Unless(target.HasInlet, RhinoReason.Missing, (target.Owner.InstanceId, nameof(target.Inlet))))
            .Map(WireShape (_) => new RoutedWire(this, source, target));

    public Option<WireShape> Shape(Document document, WireEnds wire)
        => Sockets(document, wire).Map<WireShape>(sockets => new RoutedWire(this, sockets.Source, sockets.Target));

    internal static Option<(IParameterAttributes Source, IParameterAttributes Target)> Sockets(Document document, WireEnds wire)
        => from pair in WireGraph.Endpoints(document, wire)
           from source in Optional(pair.Source.Attributes as IParameterAttributes)
           from target in Optional(pair.Target.Attributes as IParameterAttributes)
           where source.HasOutlet && target.HasInlet && WireData.TryCreate(pair.Source, pair.Target, out _)
           select (source, target);

    internal (Polyline Path, float Opacity) Resolve(PointF source, PointF target, Option<(IParameter Source, IParameter Target)> endpoints) {
        Point3d first = source.To3d();
        Point3d last = target.To3d();
        Option<Drawing> drawing = Active?.Value.Filter(static frame => frame.Current) ?? default;
        Option<(IParameter Source, IParameter Target)> sockets = ReferenceEquals(Between, s_default) && ReferenceEquals(Opacity, s_opaque)
            ? None : endpoints || drawing.Bind(frame => frame.Find(source, target));
        Polyline points = sockets.Bind(pair => Between(pair.Source, pair.Target)).IfNone(() => Path(source, target));
        Polyline path = points is { Count: >= 2 } && points[0] == first && points[^1] == last && points.All(static point => point.IsValid && point.Z is 0d)
            ? [.. points.Where((point, index) => index is 0 || point != points[index - 1])]
            : [first, last];
        Polyline drawn = (path.Count, Radius) is ( > 2, > 0f and < float.PositiveInfinity)
            ? drawing.Match(frame => frame.Fillet(path, Rounded), () => Rounded(path)) : path;
        return (drawn, ReferenceEquals(Opacity, s_opaque) ? 1f : Opacity(sockets, (float)drawn.Length) switch {
            > 0f and < 1f and var alpha => alpha,
            >= 1f => 1f,
            _ => 0f,
        });
    }

    private Polyline Rounded(Polyline path) {
        using Curve? rounded = path.FilletCorners([Arc.Unset, .. path.CornerFillets(Radius).Skip(1)]);
        using PolylineCurve? flattened = rounded?.ToPolyline(tolerance: Deviation, angleTolerance: 0d, minimumLength: 0d, maximumLength: 0d);
        return flattened?.ToPolyline() is { Count: >= 2 } line ? line : path;
    }

    // --- [INSTALLATION]

    public IO<Unit> InstallOn(Canvas canvas)
        => Scopes.Attached(from active in atomIO(Option<Drawing>.None)
                           from prior in atomIO(new Dictionary<Seq<Point3d>, Polyline>())
                           from installed in (this with { Active = active }).Install
                           from begin in CanvasPass.BeforeWires.Of(canvas).Within(_ => IO.lift(() => Optional(canvas.Document)
                               .Map(document => new Drawing(canvas, document, prior.Value))).Bind(frame => active.SwapIO(_ => frame)).Map(unit))
                           from end in CanvasPass.AfterWires.Of(canvas).Within(_ => prior.SwapIO(_ => active.Value.Map(static frame => frame.Rounded).IfNone([])).Map(unit)
                               >> active.SwapIO(static _ => None).Map(unit))
                           from released in Scopes.Released(IO.lift(canvas.ScheduleRedraw).OnMainThread)
                           from redraw in IO.lift(canvas.ScheduleRedraw)
                           select unit).OnMainThread;

    public IO<Unit> Install
        => Scopes.Acquired(
                IO.lift(() => Fault.Unless(WireShape.ShapeType is null && s_installed.Value.IsNone, RhinoReason.Taken, Optional(WireShape.ShapeType).IfNone(typeof(RoutedWire))))
                >> IO.lift(() => s_installed.Swap(_ => Some(this))).Map(unit)
                >> IO.lift(static () => ignore(WireShape.ShapeType = typeof(RoutedWire))),
                _ => (when(WireShape.ShapeType == typeof(RoutedWire), IO.lift(static () => ignore(WireShape.ShapeType = null))).As()
                    >> IO.lift(() => s_installed.Swap(held => held.Filter(route => !ReferenceEquals(route, this))))).Map(unit).OnMainThread
                    >> Redrawn)
            .OnMainThread >> Redrawn;

    private static IO<Unit> Redrawn
        => IO.lift(static () => Editor.Instance?.Canvas.ScheduleRedraw()).OnMainThread;
}

internal sealed class RoutedWire : WireShape {
    private readonly Polyline _line;
    private readonly float _opacity;

    public override RectangleF Bounds { get; }

    public RoutedWire(PointF source, PointF target) : this(WireRoute.Installed, source, target) { }

    internal RoutedWire(WireRoute route, IParameterAttributes source, IParameterAttributes target)
        : this(route, source.Outlet, target.Inlet, Some((source.Owner, target.Owner))) { }

    internal RoutedWire(WireRoute route, PointF source, PointF target, Option<(IParameter Source, IParameter Target)> endpoints = default) : base(source, target) {
        (_line, _opacity) = route.Resolve(source, target, endpoints);
        BoundingBox bounds = _line.BoundingBox;
        Bounds = RectangleF.FromSides((float)bounds.Min.X, (float)bounds.Min.Y, (float)bounds.Max.X, (float)bounds.Max.Y);
    }

    private PointF[] Solid => field ??= Points(_line);

    private PointF[][] Dashed
        => field ??= _line.ParameterAtLength(_line.Length / 2d) switch {
            > 0d and var middle when middle < _line.SegmentCount =>
                [.. Seq(Points(_line.Trim(0d, middle)), Points(_line.Trim(middle, _line.SegmentCount).AsEnumerable().Reverse())).Filter(static run => run.Length > 1)],
            _ => [Solid],
        };

    // --- [GEOMETRY]

    public override PointF Project(PointF point) => Bounds is { Width: > 0f } or { Height: > 0f } ? _line.ClosestPoint(point.To3d()).ToPointF() : Source;

    public override float DistanceTo(PointF point) => _opacity > 0f ? Project(point).Distance(point) : float.PositiveInfinity;

    public override bool Intersects(RectangleF box)
        => _opacity > 0f && Bounds.Left <= box.Right && Bounds.Right >= box.Left && Bounds.Top <= box.Bottom && Bounds.Bottom >= box.Top
            && (box.Contains(Source) || box.Contains(Target) || Solid.Zip(Solid.Skip(1)).Any(segment => new LineF(segment.First, segment.Second).Intersect(box, out _, out _) > 0));

    private static PointF[] Points(IEnumerable<Point3d> line) => [.. line.Select(static point => point.ToPointF())];

    // --- [DRAWING]

    public override void Draw(Graphics graphics, Pen edge) {
        if (_opacity <= 0f || _line.SegmentCount <= 0) return;
        using Pen? faded = _opacity < 1f && edge.Brush is SolidBrush solid
            ? new Pen(solid.Color.WithA(solid.Color.A * _opacity), edge.Thickness) {
                DashStyle = edge.DashStyle, LineCap = edge.LineCap, LineJoin = edge.LineJoin, MiterLimit = edge.MiterLimit,
            }
            : null;
        Pen ink = faded ?? edge;
        if (OperatingSystem.IsMacOS() && faded is null && _opacity < 1f && graphics.ControlObject is CGContext context) {
            context.SaveState();
            try {
                context.SetAlpha(_opacity);
                Stroke();
            } finally {
                context.RestoreState();
            }
        } else Stroke();

        void Stroke() {
            if (ink.DashStyle is { IsSolid: false }) _ = toSeq(Dashed).Iter(run => graphics.DrawLines(ink, run));
            else graphics.DrawLines(ink, Solid);
        }
    }
}
