using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Coordinates {
    extension(Point3d point) {
        public Vector3D<double> ToVector3D() => new(point.X, point.Y, point.Z);
    }

    extension(Vector3d vector) {
        public Vector3D<double> ToVector3D() => new(vector.X, vector.Y, vector.Z);
    }

    extension(Vector3D<double> point) {
        public Point3d ToPoint3d() => new(point.X, point.Y, point.Z);

        public Point3d ToPoint3d(Plane frame) => frame.PointAt(point.X, point.Y, point.Z);
    }

    extension(Interval interval) {
        public Fin<ParameterSpan> ToSpan() => ParameterSpan.Validated(interval.T0, interval.T1);
    }

    extension(Transform xform) {
        public Fin<AffineMap> ToAffine()
            => Fault.Unless(xform.IsAffine, RhinoReason.Unsupported, xform)
                .Bind(_ => AffineMap.Validated(new(xform.M00, xform.M10, xform.M20), new(xform.M01, xform.M11, xform.M21), new(xform.M02, xform.M12, xform.M22), new(xform.M03, xform.M13, xform.M23)));
    }

    extension(BoundingBox box) {
        public Fin<Bounds> ToBounds() => Bounds.Validated(box.Min.ToVector3D(), box.Max.ToVector3D());
    }

    extension(Bounds bounds) {
        public BoundingBox ToBoundingBox() => new(bounds.Min.ToPoint3d(), bounds.Max.ToPoint3d());
    }
}
