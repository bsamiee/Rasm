using System.Drawing;
using Rhino.Geometry.Intersect;
using UnitsNet;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewLine(Point2d Through, Angle Turn) {
    public static ViewLine Middle { get; } = new(new Point2d(0.5, 0.5), Angle.Zero);

    private Vector2d Along => new(double.Sin(Turn.Radians.ToDouble()), double.Cos(Turn.Radians.ToDouble()));

    public Option<Line> Across(Size frame) {
        Line course = new(new Point3d(Through.X * frame.Width, Through.Y * frame.Height, 0d), new Vector3d(Along.X, Along.Y, 0d));
        return Intersection.LineBox(course, new BoundingBox(Point3d.Origin, new Point3d(frame.Width, frame.Height, 0d)), tolerance: 0d, out Interval inside)
            ? Some(new Line(course.PointAt(inside.T0), course.PointAt(inside.T1)))
            : None;
    }

    internal rhino_view_side Beside(Guid viewport, double sign) => new() {
        viewport = viewport,
        through = new Vector2d(Through.X, Through.Y),
        toward = new Vector2d(sign * Along.Y, -sign * Along.X),
    };
}

public sealed record ViewSide(Guid Viewport, Atom<ViewLine> Line) {
    public bool Opposite { get; init; }

    internal rhino_view_side Row => Line.Value.Beside(Viewport, Opposite ? -1d : 1d);
}
