using Rasm.Geometry;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record Decomposition {
    public Transform Composed => Switch(
        rigid: static part => Transform.Translation(part.Translation) * part.Rotation,
        similarity: static part => Transform.Translation(part.Translation) * Transform.Diagonal(part.Dilation, part.Dilation, part.Dilation) * part.Rotation,
        affine: static part => Transform.Translation(part.Translation) * part.Rotation * part.Orthogonal * Transform.Diagonal(part.Diagonal) * part.Orthogonal.Transpose(),
        singular: static part => Transform.Translation(part.Translation) * part.Linear);

    private Option<(Vector3d Translation, Quaternion Turn, double Orientation, Transform Stretch)> Polar => Switch(
        rigid: static part => Some(Polarized(part.Translation, part.Rotation, Transform.Identity, new Vector3d(1d, 1d, 1d))),
        similarity: static part => Some(Polarized(part.Translation, part.Rotation, Transform.Identity, new Vector3d(part.Dilation, part.Dilation, part.Dilation))),
        affine: static part => Some(Polarized(part.Translation, part.Rotation, part.Orthogonal, part.Diagonal)),
        singular: static _ => Option<(Vector3d, Quaternion, double, Transform)>.None);

    public sealed record Rigid(Vector3d Translation, Transform Rotation) : Decomposition;

    public sealed record Similarity(Vector3d Translation, double Dilation, Transform Rotation) : Decomposition;

    public sealed record Affine(Vector3d Translation, Transform Rotation, Transform Orthogonal, Vector3d Diagonal) : Decomposition;

    public sealed record Singular(Vector3d Translation, Transform Linear) : Decomposition;

    public static Fin<Decomposition> Of(Transform xform, double tolerance)
        => !xform.IsAffine ? Fault.Of(RhinoReason.Unsupported, xform)
        : xform.DecomposeRigid(out Vector3d rigidTranslation, out Transform rigidRotation, tolerance) is not TransformRigidType.NotRigid ? new Rigid(rigidTranslation, rigidRotation)
        : xform.DecomposeSimilarity(out Vector3d similarTranslation, out double dilation, out Transform similarRotation, tolerance) is not TransformSimilarityType.NotSimilarity
            ? new Similarity(similarTranslation, dilation, similarRotation)
        : xform.DecomposeAffine(out Vector3d affineTranslation, out Transform affineRotation, out Transform orthogonal, out Vector3d diagonal)
            ? new Affine(affineTranslation, affineRotation, orthogonal, diagonal)
        : Fault.Unless(xform.DecomposeAffine(out Vector3d translation, out Transform linear), RhinoReason.Declined, xform).Map(Decomposition (_) => new Singular(translation, linear));

    public Fin<Transform> Interpolate(Decomposition other, double t)
        => (Conversions.Within(new Interval(0d, 1d), t), Toward(other)).Apply(static (at, blend) => blend(at)).As().Bind(static moved => moved);

    public Fin<Func<double, Fin<Transform>>> Toward(Decomposition other)
        => from ends in (Polar.ToFin(Fault.Of(RhinoReason.Unsupported, this)), other.Polar.ToFin(Fault.Of(RhinoReason.Unsupported, other))).Apply(static (start, end) => (Start: start, End: end)).As()
           from oriented in Fault.Unless(ends.Start.Orientation == ends.End.Orientation, RhinoReason.Mismatched, (ends.Start.Orientation, ends.End.Orientation))
           from turning in (Turned(ends.Start.Turn), Turned(ends.End.Turn)).Apply(static (start, end) => (Start: start, End: end)).As()
           select fun((double t) => Turned(Quaternion.Slerp(ends.Start.Turn, Nearer(ends.Start.Turn, ends.End.Turn), t)).Map(turn => Placed(
               ends.Start.Translation + t * (ends.End.Translation - ends.Start.Translation),
               turn * Blend(ends.Start.Stretch, ends.End.Stretch, t))));

    private static (Vector3d Translation, Quaternion Turn, double Orientation, Transform Stretch) Polarized(Vector3d translation, Transform rotation, Transform orthogonal, Vector3d diagonal) {
        Transform back = orthogonal.Transpose();
        Transform turn = rotation * orthogonal * Transform.Diagonal(double.CopySign(1d, diagonal.X), double.CopySign(1d, diagonal.Y), double.CopySign(1d, diagonal.Z)) * back;
        double orientation = double.CopySign(1d, turn.Determinant);
        return (
            translation,
            Quaternion.Rotation(Plane.WorldXY, new Plane(Point3d.Origin, orientation * (turn * Vector3d.XAxis), orientation * (turn * Vector3d.YAxis))),
            orientation,
            orthogonal * Transform.Diagonal(orientation * double.Abs(diagonal.X), orientation * double.Abs(diagonal.Y), orientation * double.Abs(diagonal.Z)) * back);
    }

    private static Quaternion Nearer(Quaternion start, Quaternion end)
        => start.A * end.A + start.B * end.B + start.C * end.C + start.D * end.D < 0d ? end * -1d : end;

    internal static Fin<Transform> Turned(Quaternion turn) => Fault.Unless(turn.GetRotation(out Transform rotation), RhinoReason.Invalid, turn).Map(_ => rotation);

    private static Transform Placed(Vector3d translation, Transform linear) => linear with { M03 = translation.X, M13 = translation.Y, M23 = translation.Z };

    private static Transform Blend(Transform start, Transform end, double t)
        => new() {
            M00 = double.Lerp(start.M00, end.M00, t), M01 = double.Lerp(start.M01, end.M01, t), M02 = double.Lerp(start.M02, end.M02, t),
            M10 = double.Lerp(start.M10, end.M10, t), M11 = double.Lerp(start.M11, end.M11, t), M12 = double.Lerp(start.M12, end.M12, t),
            M20 = double.Lerp(start.M20, end.M20, t), M21 = double.Lerp(start.M21, end.M21, t), M22 = double.Lerp(start.M22, end.M22, t),
            M33 = 1d,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Transformations {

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
