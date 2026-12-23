using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Decomposition(Vector3d Translation) {
    public sealed record Rigid(Vector3d Translation, Transform Rotation) : Decomposition(Translation);

    public sealed record Similarity(Vector3d Translation, double Dilation, Transform Rotation) : Decomposition(Translation);

    public sealed record Affine(Vector3d Translation, Transform Rotation, Transform Orthogonal, Vector3d Diagonal) : Decomposition(Translation);

    public sealed record Singular(Vector3d Translation, Transform Linear) : Decomposition(Translation);

    // --- [PARTS]

    public Transform Composed
        => Transform.Translation(Translation) * this switch {
            Rigid rigid => rigid.Rotation,
            Similarity similarity => new Transform(similarity.Dilation) * similarity.Rotation,
            Affine affine => affine.Rotation * affine.Orthogonal * Transform.Diagonal(affine.Diagonal) * affine.Orthogonal.Transpose(),
            Singular singular => singular.Linear,
        };

    public static Fin<Decomposition> Of(Transform xform, double tolerance)
        => xform switch {
            { IsValid: false } => Fault.Of(RhinoReason.Invalid, xform),
            { IsAffine: false } => Fault.Of(RhinoReason.Unsupported, xform),
            _ when tolerance is not (>= 0d and < double.PositiveInfinity) => Fault.Of(RhinoReason.OutOfRange, tolerance),
            { IsTranslation: true } => new Rigid(new Vector3d(xform.M03, xform.M13, xform.M23), Transform.Identity),
            _ when xform.DecomposeRigid(out Vector3d offset, out Transform turn, tolerance) is TransformRigidType.Rigid => new Rigid(offset, turn),
            _ when xform.DecomposeSimilarity(out Vector3d translation, out double scale, out Transform rotation, tolerance) is not TransformSimilarityType.NotSimilarity =>
                double.Abs(scale + 1d) <= tolerance ? new Rigid(translation, new Transform(-1d) * rotation) : new Similarity(translation, scale, rotation),
            _ => Factored(xform),
        };

    private static Fin<Decomposition> Factored(Transform xform)
        => xform switch {
            _ when xform.DecomposeAffine(out Vector3d shift, out Transform spin, out Transform axes, out Vector3d factors) => new Affine(shift, spin, axes, factors),
            _ when xform.DecomposeAffine(out Vector3d origin, out Transform linear) => new Singular(origin, linear),
            _ => Fault.Of(RhinoReason.Declined, xform),
        };

    // --- [INTERPOLATION]

    public static Fin<Func<double, Fin<Transform>>> Between(Transform start, Transform end, double tolerance)
        => from first in Endpoint(start, tolerance)
           from last in Endpoint(end, tolerance)
           from sample in first.Toward(last)
           select fun((double at) => at switch { 0d => start, 1d => end, _ => sample(at) });

    private static Fin<Decomposition> Endpoint(Transform value, double tolerance)
        => Of(value, tolerance).Bind(parts => parts is Affine or Singular || parts.Composed == value ? parts : Factored(value));

    public Fin<Func<double, Fin<Transform>>> Toward(Decomposition other)
        => from ends in (Polar, other.Polar).Apply(static (start, end) => (Start: start, End: end)).As()
           from oriented in Fault.Unless(ends.Start.Orientation == ends.End.Orientation, RhinoReason.Mismatched, (ends.Start.Orientation, ends.End.Orientation))
           let nearer = (ends.Start.Turn.Conjugate * ends.End.Turn).Scalar < 0d ? ends.End.Turn * -1d : ends.End.Turn
           let a = ends.Start.Stretch
           let b = ends.End.Stretch
           select fun((double t) =>
               from at in Conversions.Within(new Interval(0d, 1d), t)
               from turn in Turned(Quaternion.Slerp(ends.Start.Turn, nearer, at))
               select Transform.Translation((1d - at) * Translation + at * other.Translation) * turn * new Transform(1d) {
                   M00 = double.Lerp(a.M00, b.M00, at), M01 = double.Lerp(a.M01, b.M01, at), M02 = double.Lerp(a.M02, b.M02, at),
                   M10 = double.Lerp(a.M10, b.M10, at), M11 = double.Lerp(a.M11, b.M11, at), M12 = double.Lerp(a.M12, b.M12, at),
                   M20 = double.Lerp(a.M20, b.M20, at), M21 = double.Lerp(a.M21, b.M21, at), M22 = double.Lerp(a.M22, b.M22, at),
               });

    private Fin<(Quaternion Turn, double Orientation, Transform Stretch)> Polar
        => this switch {
            Rigid rigid => Polarized(rigid.Rotation, Transform.Identity, new Vector3d(1d, 1d, 1d)),
            Similarity { Rotation: var rotation, Dilation: var scale } => Polarized(rotation, Transform.Identity, new Vector3d(scale, scale, scale)),
            Affine affine => Polarized(affine.Rotation, affine.Orthogonal, affine.Diagonal),
            Singular => Fault.Of(RhinoReason.Unsupported, this),
        };

    private Fin<(Quaternion Turn, double Orientation, Transform Stretch)> Polarized(Transform rotation, Transform orthogonal, Vector3d diagonal) {
        Transform back = orthogonal.Transpose();
        Transform turn = rotation * orthogonal * Transform.Diagonal(double.CopySign(1d, diagonal.X), double.CopySign(1d, diagonal.Y), double.CopySign(1d, diagonal.Z)) * back;
        double orientation = double.CopySign(1d, turn.Determinant);
        return from valid in Fault.Unless(Translation.IsValid && diagonal.IsValid && double.IsFinite(turn.Determinant), RhinoReason.Invalid, (Translation, diagonal, turn))
               from invertible in Fault.Unless(diagonal is { X: not 0d, Y: not 0d, Z: not 0d }, RhinoReason.Unsupported, diagonal)
               from quaternion in Conversions.Turn(turn * new Transform(orientation))
               select (quaternion, orientation, orthogonal
                   * Transform.Diagonal(orientation * double.Abs(diagonal.X), orientation * double.Abs(diagonal.Y), orientation * double.Abs(diagonal.Z)) * back);
    }

    internal static Fin<Transform> Turned(Quaternion turn) => Fault.Unless(turn.GetRotation(out Transform rotation), RhinoReason.Invalid, turn).Map(_ => rotation);
}
