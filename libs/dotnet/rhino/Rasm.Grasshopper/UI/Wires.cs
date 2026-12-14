using System.Collections.Generic;
using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Skinning;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.UI;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IWireRoute {
    public static abstract Polyline Route(PointF source, PointF target);

    public static virtual float Radius => 0f;

    public static virtual float Opacity(Func<Option<(IParameter Source, IParameter Target)>> ends, float length) => 1f;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RoutedWire<TRoute> : WireShape where TRoute : IWireRoute {

    // --- [STATE]

    private readonly Polyline _line;
    private readonly double _length;
    private readonly float _opacity;
    private PointF[][]? _solid;
    private PointF[][]? _dashed;

    public RoutedWire(PointF source, PointF target) : base(source, target) {
        _line = (TRoute.Route(source, target), TRoute.Radius) switch {
            ( { Count: > 2 } route, > 0f and var radius) => [route[0].ToPointF().To3d(),
                .. Enumerable.Range(1, route.Count - 2).SelectMany(index => Corner(route[index - 1].ToPointF(), route[index].ToPointF(), route[index + 1].ToPointF(), radius)).Select(static point => point.To3d()),
                route[^1].ToPointF().To3d()],
            var (route, _) => route,
        };
        Memo<Option<(IParameter Source, IParameter Target)>> ends = memo(() =>
            from objects in Optional((Canvas.CurrentlyDrawingCanvas ?? Editor.Instance?.Canvas)?.Document?.Objects)
            from start in Optional(objects.FindByOutlet(source))
            from end in Optional(objects.FindByInlet(target))
            select (start, end));
        _length = _line.Length;
        _opacity = TRoute.Opacity(() => ends.Value, (float)_length);
        BoundingBox box = _line.BoundingBox;
        Bounds = RectangleF.FromSides((float)box.Min.X, (float)box.Min.Y, (float)box.Max.X, (float)box.Max.Y);
    }

    // --- [GEOMETRY]

    public override RectangleF Bounds { get; }

    public override PointF Project(PointF point) => _line.ClosestPoint(point.To3d()).ToPointF();

    public override float DistanceTo(PointF point) => _opacity > 0f ? Project(point).Distance(point) : float.PositiveInfinity;

    public override bool Intersects(RectangleF box)
        => _opacity > 0f && Bounds.Intersects(box) && (box.Contains(Source) || Enumerable.Range(1, int.Max(0, _line.Count - 1))
            .Any(index => new LineF(_line[index - 1].ToPointF(), _line[index].ToPointF()).Intersect(box, out _, out _) > 0));

    private static PointF[] Corner(PointF before, PointF at, PointF after, float radius) {
        float left = at.Distance(before);
        float right = at.Distance(after);
        return float.Min(radius, float.Min(left, right) / 2f) switch {
            > 0f and var reach => ArcF.CreateTangent(new LineF(at, before).PointAt(reach / left), new LineF(at, after).PointAt(reach / right), at) switch {
                { IsUnset: true } => [at],
                var arc => arc.Divide(deviation: 0.1),
            },
            _ => [at],
        };
    }

    // --- [DRAWING]

    public override void Draw(Graphics graphics, Pen edge) {
        using Pen? faded = _opacity is > 0f and < 1f && edge.Brush is SolidBrush solid
            ? new(solid.Color.WithA(solid.Color.A * _opacity), edge.Thickness) { DashStyle = edge.DashStyle, LineCap = edge.LineCap, LineJoin = edge.LineJoin, MiterLimit = edge.MiterLimit }
            : null;
        PointF[][] runs = _opacity switch {
            <= 0f => [],
            _ when edge.DashStyle is { IsSolid: false } => _dashed ??= Dashed(),
            _ => _solid ??= [Points(_line)],
        };
        System.Array.ForEach(runs, run => graphics.DrawLines(faded ?? edge, run));

        PointF[][] Dashed() {
            double middle = _line.ParameterAtLength(_length / 2.0);
            return [Points(_line.Trim(0.0, middle)), Points(_line.Trim(middle, _line.Count - 1).AsEnumerable().Reverse())];
        }

        static PointF[] Points(IEnumerable<Point3d> line) => [.. line.Select(static point => point.ToPointF())];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StraightRoute : IWireRoute {
    public static Polyline Route(PointF source, PointF target) => [source.To3d(), target.To3d()];
}

public sealed class OrthogonalRoute : IWireRoute {
    public static Polyline Route(PointF source, PointF target) => Route(source, target, stub: 60f, flat: 3f);

    public static Polyline Route(PointF source, PointF target, float stub, float flat) {
        float rise = Math.Abs(target.Y - source.Y);
        float middle = (source.X + target.X) / 2f;
        float track = rise >= 2f * stub ? (source.Y + target.Y) / 2f : Math.Max(source.Y, target.Y) + stub;
        return (target.X >= source.X, rise < flat || rise < 0.01f * (target.X - source.X)) switch {
            (true, true) => StraightRoute.Route(source, target),
            (true, false) => [source.To3d(), new(middle, source.Y, 0d), new(middle, target.Y, 0d), target.To3d()],
            (false, _) => [source.To3d(), source.Move(stub, 0f).To3d(), new(source.X + stub, track, 0d), new(target.X - stub, track, 0d), target.Move(-stub, 0f).To3d(), target.To3d()],
        };
    }
}

public static class Wires {

    // --- [ROUTES]

    private static readonly IO<Unit> s_redrawn = IO.lift(static () => Optional(Editor.Instance).Iter(static editor => editor.Canvas.ScheduleRedraw()));

    public static IO<Unit> Route<TRoute>() where TRoute : IWireRoute
        => from free in IO.lift(static () => Fault.Unless(WireShape.ShapeType is null, RhinoReason.Taken, WireShape.ShapeType))
           from routed in use(IO.lift(static () => WireShape.ShapeType = typeof(RoutedWire<TRoute>)), static held =>
               when(IO.lift(() => WireShape.ShapeType == held), IO.lift(static () => { WireShape.ShapeType = null; })).As() >> s_redrawn)
           from redrawn in s_redrawn
           select unit;

    // --- [HIGHLIGHTS]

    public static IO<Unit> Highlight(Canvas canvas, Func<Seq<WireEnds>> wires)
        => IO.lift(static () => Atom(HashMap<WireEnds, WireShape>())).Bind(drawn =>
            Canvases.Painted(h => canvas.BeforePaintWires += h, h => canvas.BeforePaintWires -= h, (args, document) => {
                HashMap<WireEnds, WireShape> prior = drawn.Value;
                Type kind = WireShape.ShapeType ?? typeof(WireShapeDefault);
                Seq<(WireEnds Ends, WireKind Kind, WireShape Shape)> shown = wires().Distinct().Choose(ends =>
                    from source in Optional(document.Objects.FindParameter(ends.Source))
                    from target in Optional(document.Objects.FindParameter(ends.Target))
                    from outlet in Optional(source.Attributes as IParameterAttributes).Filter(static attributes => attributes.HasOutlet)
                    from inlet in Optional(target.Attributes as IParameterAttributes).Filter(static attributes => attributes.HasInlet)
                    select (ends, WiresSkin.ResolveKind(source, target), prior.Find(ends)
                        .Filter(shape => shape.GetType() == kind && (shape.Source, shape.Target) == (outlet.Outlet, inlet.Inlet))
                        .IfNone(() => WireShape.Create(outlet, inlet)))).Strict();
                drawn.Swap(_ => toHashMap(shown.Map(static wire => (wire.Ends, wire.Shape))));
                shown.Filter(wire => wire.Shape.Bounds.Intersects(args.Canvas.VisibleFrame))
                    .GroupBy(static wire => wire.Kind, static wire => wire.Shape).AsIterable()
                    .Iter(shapes => {
                        using Pen pen = new(args.Skin.Wires.Glow, args.Skin.Wires[shapes.Key].Outer.Width + 4f);
                        shapes.AsIterable().Iter(shape => shape.Draw(args.Graphics.Content, pen));
                    });
            }));
}
