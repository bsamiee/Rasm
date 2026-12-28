using System.Runtime.Intrinsics;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Splines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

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

    extension(Curve curve) {
        public Fin<ParametricCurve> ToParametric(double tolerance, Option<Plane> frame = default)
            => curve is PolyCurve whole
                ? toSeq(Enumerable.Range(0, whole.SegmentCount)).Traverse(at => Conversions.Required(whole.SegmentCurve(at), at).Bind(piece => piece.ToParametric(tolerance, frame))).As()
                    .Bind(pieces => ParametricCurve.Joined.Validated(pieces, tolerance)).Map(static ParametricCurve (joined) => joined)
                    .MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, tolerance))
                : curve.Spline(frame.Map(static held => Transform.PlaneToPlane(held, Plane.WorldXY)).IfNone(Transform.Identity));

        private Fin<ParametricCurve> Spline(Transform local) {
            using NurbsCurve? converted = curve is NurbsCurve ? null : curve.ToNurbsCurve();
            return from nurbs in Conversions.Required(curve as NurbsCurve ?? converted)
                   let controls = toSeq(nurbs.Points).Strict()
                   from spline in (
                       from axis in KnotVector.Validated(nurbs.Degree, [nurbs.Knots.SuperfluousKnot(start: true), .. nurbs.Knots, nurbs.Knots.SuperfluousKnot(start: false)])
                       from net in ControlNet.Of([axis], controls.Map(control => (local * control.Location).ToVector3D()), controls.Map(static control => control.Weight))
                       from made in ParametricCurve.Spline.Validated(net)
                       select (ParametricCurve)made).MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, curve.ObjectType))
                   select spline;
        }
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

    extension(Bounds bounds) {
        public BoundingBox ToBoundingBox() => new(bounds.Min.ToPoint3d(), bounds.Max.ToPoint3d());
    }
}
