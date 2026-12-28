using System.ComponentModel;
using MathNet.Numerics.LinearAlgebra.Double;
using MathNet.Numerics.LinearAlgebra.Factorization;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Parts of an affine transform. It scales by the diagonal along the orthogonal axes, then turns, then moves. A scale below 0 mirrors, and a scale of 0 flattens")]
public sealed record Decomposition(Vector3d Translation, Transform Rotation, Transform Orthogonal, Vector3d Diagonal) {
    [Description("Scale that is the same in every direction. A rigid transform has 1, or -1 where it also mirrors")]
    public Option<double> Dilation => Conversions.Present(Diagonal.X == Diagonal.Y && Diagonal.Y == Diagonal.Z, Diagonal.X);

    public Transform Composed => Transform.Translation(Translation) * Rotation * Stretched(Diagonal);

    private Transform Stretched(Vector3d diagonal) => Orthogonal * Transform.Diagonal(diagonal) * Orthogonal.Transpose();

    public static Fin<Decomposition> Of(Transform xform, double tolerance)
        => xform switch {
            { IsValid: false } => Fault.Of(RhinoReason.Invalid, xform),
            { IsAffine: false } => Fault.Of(RhinoReason.Unsupported, xform),
            _ when tolerance is not (>= 0d and < double.PositiveInfinity) => Fault.Of(RhinoReason.OutOfRange, tolerance),
            { IsTranslation: true } => Uniform(new Vector3d(xform.M03, xform.M13, xform.M23), Transform.Identity, 1d),
            _ when xform.DecomposeRigid(out Vector3d offset, out Transform turn, tolerance) is TransformRigidType.Rigid => Uniform(offset, turn, 1d),
            _ when xform.DecomposeSimilarity(out Vector3d translation, out double scale, out Transform rotation, tolerance) is not TransformSimilarityType.NotSimilarity =>
                Uniform(translation, rotation, double.Abs(scale + 1d) <= tolerance ? -1d : scale),
            _ => Factored(xform),
        };

    private static Decomposition Uniform(Vector3d translation, Transform rotation, double scale) => new(translation, rotation, Transform.Identity, new Vector3d(scale, scale, scale));

    private static Decomposition Factored(Transform xform) {
        return xform.DecomposeAffine(out Vector3d shift, out Transform spin, out Transform axes, out Vector3d factors)
            ? new(shift, spin, axes, factors)
            : Flattening(DenseMatrix.OfColumnArrays([xform.M00, xform.M10, xform.M20], [xform.M01, xform.M11, xform.M21], [xform.M02, xform.M12, xform.M22]).Svd());

        Decomposition Flattening(Svd<double> parts)
            => new(new Vector3d(xform.M03, xform.M13, xform.M23), Linear(parts.U * parts.VT), Linear(parts.VT.Transpose()), new Vector3d(parts.S[0], parts.S[1], parts.S[2]));

        static Transform Linear(MathNet.Numerics.LinearAlgebra.Matrix<double> matrix) => new(1d) {
            M00 = matrix[0, 0], M01 = matrix[0, 1], M02 = matrix[0, 2],
            M10 = matrix[1, 0], M11 = matrix[1, 1], M12 = matrix[1, 2],
            M20 = matrix[2, 0], M21 = matrix[2, 1], M22 = matrix[2, 2],
        };
    }

    // --- [INTERPOLATION]

    public static Fin<Func<double, Fin<Transform>>> Between(Transform start, Transform end, double tolerance)
        => from first in Of(start, tolerance)
           from last in Of(end, tolerance)
           from sample in (first.Composed == start ? first : Factored(start)).Toward(last.Composed == end ? last : Factored(end))
           select fun((double at) => at switch { 0d => start, 1d => end, _ => sample(at) });

    public Fin<Func<double, Fin<Transform>>> Toward(Decomposition other)
        => from ends in (Polar(), other.Polar()).Apply(static (start, end) => (Start: start, End: end)).As()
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

    private Fin<(Quaternion Turn, double Orientation, Transform Stretch)> Polar() {
        Transform turn = Rotation * Stretched(new Vector3d(double.CopySign(1d, Diagonal.X), double.CopySign(1d, Diagonal.Y), double.CopySign(1d, Diagonal.Z)));
        double orientation = double.CopySign(1d, turn.Determinant);
        return from valid in Fault.Unless(Translation.IsValid && Diagonal.IsValid && double.IsFinite(turn.Determinant), RhinoReason.Invalid, (Translation, Diagonal, turn))
               from invertible in Fault.Unless(Diagonal is { X: not 0d, Y: not 0d, Z: not 0d }, RhinoReason.Unsupported, Diagonal)
               from quaternion in Conversions.Turn(turn * new Transform(orientation))
               select (quaternion, orientation, Stretched(new Vector3d(orientation * double.Abs(Diagonal.X), orientation * double.Abs(Diagonal.Y), orientation * double.Abs(Diagonal.Z))));
    }

    internal static Fin<Transform> Turned(Quaternion turn) => Fault.Unless(turn.GetRotation(out Transform rotation), RhinoReason.Invalid, turn).Map(_ => rotation);
}
