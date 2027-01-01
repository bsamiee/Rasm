using System.Runtime.Intrinsics;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Coordinates {
    extension(Point3d point) {
        public Vector3D<double> ToVector3D() => new(point.X, point.Y, point.Z);
        public System.Numerics.Complex ToComplex(Plane frame) => (point - frame.Origin).ToComplex(frame);
    }

    extension(Vector3d vector) {
        public Vector3D<double> ToVector3D() => new(vector.X, vector.Y, vector.Z);
        public System.Numerics.Complex ToComplex(Plane frame) => new(vector * frame.XAxis, vector * frame.YAxis);
    }

    extension(Vector3D<double> point) {
        public Point3d ToPoint3d() => new(point.X, point.Y, point.Z);
        public Point3d ToPoint3d(Plane frame) => frame.PointAt(point.X, point.Y, point.Z);
        public Vector3d ToDirection() => new(point.X, point.Y, point.Z);
    }

    extension(Interval interval) {
        public Fin<ParameterSpan> ToSpan() => ParameterSpan.Validated(interval.T0, interval.T1).MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, interval));
    }

    extension(ParameterSpan span) {
        public Interval ToInterval() => new(span.Start, span.End);
    }

    extension(Vector256<double> control) {
        public Point4d ToPoint4d() => new(control[0], control[1], control[2], control[3]);
    }

    extension(KnotVector axis) {
        public Seq<double> HostKnots => axis.Knots.Skip(1).Take(axis.Knots.Count - 2).Strict();
    }

    extension(ControlNet net) {
        internal IO<T> Filled<T>(Func<T?> create, Action<T> knots, Func<T, int, Point4d, bool> set) where T : GeometryBase
            => Scopes.Transfer(create, shape =>
                from assigned in IO.lift(() => knots(shape))
                from written in Calls.Accepted(() => net.Controls.Index().All(row => set(shape, row.Index, row.Item.ToPoint4d())))
                from valid in IO.lift(() => Calls.Validated<T>(shape, nameof(ControlNet)))
                select valid);
    }

    extension(Transform xform) {
        public Fin<AffineMap> ToAffine()
            => xform.IsAffine
                ? AffineMap.Validated((xform * Vector3d.XAxis).ToVector3D(), (xform * Vector3d.YAxis).ToVector3D(), (xform * Vector3d.ZAxis).ToVector3D(), (xform * Point3d.Origin).ToVector3D())
                    .MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, xform))
                : Fault.Of(RhinoReason.Unsupported, xform);
    }

    extension(AffineMap map) {
        public Fin<Transform> ToTransform()
            => Transform.ChangeBasis(map.Translation.ToPoint3d(), map.X.ToDirection(), map.Y.ToDirection(), map.Z.ToDirection(),
                Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.ZAxis) switch {
                { IsValid: true } transform => transform,
                    _ => Fault.Of(RhinoReason.Invalid, map),
                };
    }

    extension(BoundingBox box) {
        public Fin<Bounds> ToBounds() => Bounds.Validated(box.Min.ToVector3D(), box.Max.ToVector3D()).MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, box));
    }

    extension(Box box) {
        public Fin<ScalarField.Transformed> ToField()
            => (from extent in new BoundingBox(box.X.Min, box.Y.Min, box.Z.Min, box.X.Max, box.Y.Max, box.Z.Max).ToBounds()
                from map in Transform.PlaneToPlane(Plane.WorldXY, box.Plane).ToAffine()
                from moved in ScalarField.Transformed.Validated(new ScalarField.Box(extent), map, RhinoMath.ZeroTolerance)
                select moved).MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, box));
    }

    extension(Bounds bounds) {
        public BoundingBox ToBoundingBox() => new(bounds.Min.ToPoint3d(), bounds.Max.ToPoint3d());
    }
}
