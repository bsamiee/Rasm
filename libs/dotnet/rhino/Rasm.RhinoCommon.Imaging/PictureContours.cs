using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Imaging;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PictureContours {
    extension(Rectangle3d sheet) {
        public Widget Contour(PixelExtent extent, DistanceField.Placed boundary, WidgetStyle? style = null, Option<UnitRect> clip = default) {
            Rectangle3d region = clip.Map(area => sheet.Cropped(area)).IfNone(sheet);
            Plane plane = sheet.Plane with { Origin = sheet.PointAt(0d, 1d) };
            Transform mapped = Transform.PlaneToPlane(Plane.WorldXY, plane)
                * Transform.Scale(Plane.WorldXY, sheet.Width / extent.Width, -sheet.Height / extent.Height, 1d);
            return region is not { IsValid: true, Width: > 0d, Height: > 0d } ? Widget.Empty : new WidgetPart(new Primitive.Built((mapped, boundary, region), conditions => IO.lift(() =>
                Contours(boundary, mapped, region, conditions.Tolerances.Absolute)))) {
                Role = WidgetRole.Line, Style = style ?? WidgetStyle.Empty,
            };
        }
    }

    private static Seq<GeometryBase> Contours(DistanceField field, Transform transform, Rectangle3d region, double tolerance)
        => field switch {
            DistanceField.Placed placed => Contours(placed.Field, transform * Transform.Translation(placed.Center.X, placed.Center.Y, 0d)
                * Transform.Rotation((double)placed.Rotation.Radians, Vector3d.ZAxis, Point3d.Origin), region, tolerance),
            DistanceField.Inverted inverted => Contours(inverted.Field, transform, region, tolerance),
            DistanceField.Joined { Amount: 0f } morph when morph.Operation == ShapeOperation.Morph => Contours(morph.First, transform, region, tolerance),
            DistanceField.Joined { Amount: 1f } morph when morph.Operation == ShapeOperation.Morph => Contours(morph.Second, transform, region, tolerance),
            _ => Curves(field).Bind(make => {
                using Curve? source = make();
                bool deformable = source is { IsDeformable: true };
                using NurbsCurve? converted = deformable ? null : source?.ToNurbsCurve();
                return (deformable ? source : converted) is { IsClosed: true, IsValid: true } curve && curve.Transform(transform)
                    ? Clipped(curve, region, tolerance) : Seq<GeometryBase>();
            }).Strict(),
        };

    private static Seq<Func<Curve?>> Curves(DistanceField field)
        => field switch {
            DistanceField.Shape({ Exponent: 2f } shape, var half) when shape.Kind == ShapeKind.Ellipse => [() => new Ellipse(Plane.WorldXY, half.X, half.Y).ToNurbsCurve()],
            DistanceField.Shape({ Exponent: 1f } shape, var half) when shape.Kind == ShapeKind.Ellipse => [
                () => new PolylineCurve([new Point3d(half.X, 0d, 0d), new Point3d(0d, half.Y, 0d), new Point3d(-half.X, 0d, 0d),
                    new Point3d(0d, -half.Y, 0d), new Point3d(half.X, 0d, 0d)]),
            ],
            DistanceField.Shape({ Roundness: >= 0f and <= 1f and var rounding } shape, { X: > 0f, Y: > 0f } half) when shape.Kind == ShapeKind.Box
                => [() => BoxCurve(half, rounding * float.Min(half.X, half.Y))],
            DistanceField.Shape({ Exponent: 2f, Inset: > 0f and var inset } shape, var half) when shape.Kind == ShapeKind.Ring && half.X == half.Y
                => Seq(half.X, half.X * (1f - inset)).Filter(static radius => radius > 0f)
                    .Map<Func<Curve?>>(static radius => () => new Circle(Plane.WorldXY, radius).ToNurbsCurve()),
            DistanceField.Shape({ Apex: var apex, Roundness: 0f } shape, var half) when shape.Kind == ShapeKind.Triangle => [() => new PolylineCurve([
                new Point3d(-half.X, -half.Y, 0d), new Point3d(half.X, -half.Y, 0d), new Point3d(apex * half.X, half.Y, 0d), new Point3d(-half.X, -half.Y, 0d),
            ])],
            DistanceField.Empty or DistanceField.Shape or DistanceField.Capsule or DistanceField.Traced or DistanceField.Placed or DistanceField.Inverted or DistanceField.Outlined or DistanceField.Repeated
                or DistanceField.Joined => [],
        };

    private static Seq<GeometryBase> Clipped(Curve curve, Rectangle3d region, double tolerance) {
        using NurbsCurve edge = region.ToNurbsCurve();
        using CurveIntersections? hits = Intersection.CurveCurve(curve, edge, tolerance, tolerance);
        Interval domain = curve.Domain;
        Seq<double> cuts = toSeq(Conversions.Rows(hits).Bind(static hit => hit.IsOverlap ? Seq(hit.OverlapA.T0, hit.OverlapA.T1) : Seq(hit.ParameterA))
            .Filter(at => domain.IncludesParameter(at, strict: true)).Distinct().Order()).Strict();
        return Conversions.Rows<GeometryBase>(domain.T0.Cons(cuts).Zip(cuts.Add(domain.T1), static (from, to) => new Interval(from, to))
            .Filter(span => region.Contains(curve.PointAt(span.Mid)) is PointContainment.Inside or PointContainment.Coincident)
            .Map(span => curve.Trim(span)));
    }

    private static Curve? BoxCurve(Vector2 half, float radius) {
        Rectangle3d bounds = new(Plane.WorldXY, new Interval(-half.X, half.X), new Interval(-half.Y, half.Y));
        return radius switch {
            0f => bounds.ToNurbsCurve(),
            _ when radius < float.Min(half.X, half.Y) => Curve.CreateArcCornerRectangle(bounds, radius),
            _ when half.X == half.Y => new ArcCurve(new Circle(Plane.WorldXY, radius)),
            _ => Capsule(half - new Vector2(radius), radius),
        };
    }

    private static PolyCurve Capsule(Vector2 reach, double radius) {
        Point3d center = new(reach.X, reach.Y, 0d);
        double turn = double.Atan2(reach.Y, reach.X) - double.Pi / 2d;
        Arc near = new(new Circle(center, radius), new Interval(turn, turn + double.Pi));
        Arc far = new(new Circle(Point3d.Origin - (center - Point3d.Origin), radius), new Interval(turn + double.Pi, turn + double.Tau));
        PolyCurve outline = new();
        _ = outline.Append(near);
        _ = outline.Append(new Line(near.EndPoint, far.StartPoint));
        _ = outline.Append(far);
        _ = outline.Append(new Line(far.EndPoint, near.StartPoint));
        return outline;
    }
}
