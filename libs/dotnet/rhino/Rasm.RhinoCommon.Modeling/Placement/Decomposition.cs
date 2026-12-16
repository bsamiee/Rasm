using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Decomposition {
    public sealed record Rigid(Vector3d Translation, Transform Rotation) : Decomposition;

    public sealed record Similarity(Vector3d Translation, double Dilation, Transform Rotation) : Decomposition;

    public sealed record Affine(Vector3d Translation, Transform Rotation, Transform Orthogonal, Vector3d Diagonal) : Decomposition;

    public sealed record Singular(Vector3d Translation, Transform Linear) : Decomposition;

    // --- [PARTS]

    public Transform Composed
        => this switch {
            Rigid { Translation: var translation, Rotation: var rotation } => Transform.Translation(translation) * rotation,
            Similarity { Translation: var translation, Dilation: var dilation, Rotation: var rotation } =>
                Transform.Translation(translation) * Transform.Diagonal(dilation, dilation, dilation) * rotation,
            Affine { Translation: var translation, Rotation: var rotation, Orthogonal: var orthogonal, Diagonal: var diagonal } =>
                Transform.Translation(translation) * rotation * orthogonal * Transform.Diagonal(diagonal) * orthogonal.Transpose(),
            Singular { Translation: var translation, Linear: var linear } => Transform.Translation(translation) * linear,
        };

    public static Fin<Decomposition> Of(Transform xform, double tolerance)
        => xform switch {
            { IsAffine: false } => Fault.Of(RhinoReason.Unsupported, xform),
            _ when tolerance is not (>= 0d and < double.PositiveInfinity) => Fault.Of(RhinoReason.OutOfRange, tolerance),
            _ when xform.DecomposeRigid(out Vector3d offset, out Transform turn, tolerance) is TransformRigidType.Rigid => new Rigid(offset, turn),
            _ when xform.DecomposeSimilarity(out Vector3d translation, out double scale, out Transform rotation, tolerance) is not TransformSimilarityType.NotSimilarity =>
                double.Abs(scale + 1d) <= tolerance ? new Rigid(translation, Transform.Scale(Point3d.Origin, -1d) * rotation) : new Similarity(translation, scale, rotation),
            _ when xform.DecomposeAffine(out Vector3d shift, out Transform spin, out Transform axes, out Vector3d factors) => new Affine(shift, spin, axes, factors),
            _ when xform.DecomposeAffine(out Vector3d origin, out Transform linear) => new Singular(origin, linear),
            _ => Fault.Of(RhinoReason.Declined, xform),
        };

    // --- [INTERPOLATION]

    public Fin<Func<double, Fin<Transform>>> Toward(Decomposition other)
        => from ends in (Polar, other.Polar).Apply(static (start, end) => (Start: start, End: end)).As()
           from oriented in Fault.Unless(ends.Start.Orientation == ends.End.Orientation, RhinoReason.Mismatched, (ends.Start.Orientation, ends.End.Orientation))
           let start = ends.Start
           let end = ends.End
           let nearer = (start.Turn.Conjugate * end.Turn).Scalar < 0d ? end.Turn * -1d : end.Turn
           select fun((double t) => {
               Vector3d Blend(Vector3d axis) => (1d - t) * (start.Stretch * axis) + t * (end.Stretch * axis);

               return from at in Conversions.Within(new Interval(0d, 1d), t)
                      from turn in Turned(Quaternion.Slerp(start.Turn, nearer, at))
                      select Transform.Translation((1d - at) * start.Translation + at * end.Translation) * turn
                          * Transform.Shear(Plane.WorldXY, Blend(Vector3d.XAxis), Blend(Vector3d.YAxis), Blend(Vector3d.ZAxis));
           });

    private Fin<(Vector3d Translation, Quaternion Turn, double Orientation, Transform Stretch)> Polar
        => this switch {
            Rigid { Translation: var translation, Rotation: var rotation } => Polarized(translation, rotation, Transform.Identity, new Vector3d(1d, 1d, 1d)),
            Similarity { Translation: var translation, Dilation: var dilation, Rotation: var rotation } =>
                Polarized(translation, rotation, Transform.Identity, new Vector3d(dilation, dilation, dilation)),
            Affine { Translation: var translation, Rotation: var rotation, Orthogonal: var orthogonal, Diagonal: var diagonal } => Polarized(translation, rotation, orthogonal, diagonal),
            Singular => Fault.Of(RhinoReason.Unsupported, this),
        };

    private static Fin<(Vector3d Translation, Quaternion Turn, double Orientation, Transform Stretch)> Polarized(Vector3d translation, Transform rotation, Transform orthogonal, Vector3d diagonal) {
        Transform back = orthogonal.Transpose();
        Transform turn = rotation * orthogonal * Transform.Diagonal(double.CopySign(1d, diagonal.X), double.CopySign(1d, diagonal.Y), double.CopySign(1d, diagonal.Z)) * back;
        double orientation = double.CopySign(1d, turn.Determinant);
        Transform proper = turn * Transform.Scale(Point3d.Origin, orientation);
        return Conversions.Turn(proper)
            .Map(quaternion => (translation, quaternion, orientation, orthogonal * Transform.Diagonal(orientation * double.Abs(diagonal.X), orientation * double.Abs(diagonal.Y), orientation * double.Abs(diagonal.Z)) * back));
    }

    internal static Fin<Transform> Turned(Quaternion turn) => Fault.Unless(turn.GetRotation(out Transform rotation), RhinoReason.Invalid, turn).Map(_ => rotation);
}
