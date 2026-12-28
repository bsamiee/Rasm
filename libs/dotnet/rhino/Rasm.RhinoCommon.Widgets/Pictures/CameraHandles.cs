using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Widgets.Pictures;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CameraHandles {
    public static Widget Rail(Bound<Seq<Point3d>> vertices, bool closed, bool target, bool guides, Func<int, string> label) {
        Seq<Bound<Point3d>> points = vertices.Value.IfNone([]).Map((_, index) =>
            vertices.Focused(held => held.At(index), (held, position) => toSeq(toList(held).SetItem(index, position))) with {
                Key = new Key.Ordinal((uint)index).Under(vertices.Key),
                Name = $"{vertices.Name} · {label(index)}",
            }).Strict();
        return Monoid.combine(points.Map(point => (Widget)Handles.Point(point).Gripped(grip => grip with {
            Style = grip.Style with {
                Point = target ? Rhino.Display.PointStyle.ControlPoint : Rhino.Display.PointStyle.RoundControlPoint,
                Reveal = WidgetReveal.Always,
                OccludedOpacity = 0.65d,
            },
            Tooltip = point.Name,
        }))) + (guides && points.Count > 1 ? new Widget(Stroke(points.Map(static point => (ScalarPoint)point), target, closed)) : Widget.Empty);
    }

    public static Widget Rail(CameraPath.FromPoints path, bool target, Option<int> active = default)
        => new([
            .. path.Vertices.Count > 1 ? Seq(Stroke(path, target)) : [],
            .. active.Bind(index => path.Vertices.At(index)).Map(point => new WidgetPart(new Primitive.Grip(point) {
                Marker = target ? GripUserInterfaceObjectShape.Square : GripUserInterfaceObjectShape.Circle,
            }) { Role = WidgetRole.Caught }).ToSeq(),
        ]);

    private static WidgetPart Stroke(CameraPath.FromPoints path, bool target) => Stroke(path.Vertices.Map(static point => (ScalarPoint)point), target, path.IsClosed);

    private static WidgetPart Stroke(Seq<ScalarPoint> points, bool target, bool closed)
        => new(new Primitive.Path(points) { Closed = closed, End = closed || target ? DimensionStyle.ArrowType.None : DimensionStyle.ArrowType.OpenArrow }) {
            Role = target ? WidgetRole.Guide : WidgetRole.Track,
            Style = new WidgetStyle { OccludedOpacity = 0.55d },
        };

    public static Widget Frustum(CameraView camera)
        => camera.Edges(new Interval(0d, camera.TargetDepth)).Map(static edges =>
            new Widget(new WidgetPart(edges.Map<Primitive>(static line => new Primitive.Path((ScalarPoint)line.From, (ScalarPoint)line.To))) {
                Role = WidgetRole.Guide,
                Style = new WidgetStyle { OccludedOpacity = 1d },
            })).IfFail(Widget.Empty);
}
